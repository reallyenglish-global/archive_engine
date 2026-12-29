# frozen_string_literal: true

require 'digest'
require 'openssl'
require 'tempfile'
require 'zlib'

module ArchiveEngine
  # One encrypted file in the archive-2 format:
  #
  #   ARCHIVE-2\n
  #   {header JSON}\n       clear text, authenticated
  #   nonce, AES-256-GCM(gzip(records)), tag
  #
  # Records are lines: "r\ttable\trow", "b\tid\tbase64" and, last, "m\tmanifest".
  # Rows are PostgreSQL's own jsonb text and never pass through Ruby's JSON, so
  # numbers keep their exact value.
  #
  # Writing reads the database only. Nothing here deletes.
  class ArchiveFile
    FORMAT = 'archive-2'
    MAGIC = "ARCHIVE-2\n".b.freeze
    KEY_BYTES = 32
    NONCE_BYTES = 12
    TAG_BYTES = 16
    CHUNK_BYTES = 64 * 1024
    MAX_HEADER_BYTES = 4096
    FETCH_ROWS = 200
    STATEMENT_TIMEOUT = '15s'

    # Sends compressed bytes through the cipher on their way to the file.
    EncryptedOutput = Struct.new(:file, :cipher, :max_bytes) do
      def write(data)
        return 0 if data.empty?
        raise Invalid, 'archive is larger than its byte limit' if file.pos + data.bytesize + TAG_BYTES > max_bytes

        file.write(cipher.update(data))
        data.bytesize
      end
    end

    # @param data_key [String] 32 random bytes used for this file only
    def initialize(path:, data_key:)
      raise Invalid, 'a 32-byte binary key is required' unless Keyring.key?(data_key)

      @path = path
      @key = data_key
    end

    # Refuses to overwrite. The file is read back and checked before returning,
    # and removed when anything fails.
    # @param header [Hash] clear-text facts for whoever finds the object
    # @param expected_selection [String, nil] digest from Selection, to refuse rows that changed since
    # @return [Hash] manifest plus the size and SHA-256 of the file
    def write(scope, header: {}, max_bytes: 1.gigabyte, expected_selection: nil)
      created = false
      File.open(@path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        created = true
        file.binmode
        encrypt(file, header_line(scope, header), max_bytes) do |output|
          Selection.new(scope).each(output, expected: expected_selection)
        end
        file.fsync
      end
      result = read { |manifest, _rows, _blobs| manifest }
               .merge(byte_size: File.size(@path), sha256: Digest::SHA256.file(@path).hexdigest)
      created = false
      result
    ensure
      File.delete(@path) if created
    end

    # Yields the manifest, an enumerator of [table, json text] and an enumerator
    # of [blob id, bytes]. The file is authenticated and its contents are
    # counted before anything is yielded.
    def read
      Tempfile.create('archive', File.dirname(@path), binmode: true) do |plain|
        # Unlinked at once: a killed process leaves no readable rows behind.
        File.unlink(plain.path)
        header = decrypt(plain)
        yield verified_manifest(plain, header), records(plain, 'r'), blobs(plain)
      end
    end

    private

    def header_line(scope, header)
      line = JSON.generate(header.merge(format: FORMAT, scope_type: scope.scope_type, scope_id: scope.scope_id))
      raise Invalid, 'header is too large' if line.bytesize >= MAX_HEADER_BYTES || line.include?("\n")

      "#{line}\n".b
    end

    def encrypt(file, header, max_bytes)
      cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
      cipher.key = @key
      file.write(MAGIC, header, cipher.random_iv)
      cipher.auth_data = MAGIC + header
      gzip = Zlib::GzipWriter.new(EncryptedOutput.new(file, cipher, max_bytes))
      yield gzip
      gzip.finish
      file.write(cipher.final, cipher.auth_tag)
    end

    # @return [Hash] the authenticated header
    def decrypt(plain)
      File.open(@path, 'rb') do |file|
        raise Invalid, 'not an archive' unless file.read(MAGIC.bytesize) == MAGIC

        header = file.gets("\n", MAX_HEADER_BYTES).to_s
        remaining = file.size - file.pos - NONCE_BYTES - TAG_BYTES
        raise Invalid, 'not an archive' if remaining.negative? || !header.end_with?("\n")

        cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
        cipher.key = @key
        cipher.iv = file.read(NONCE_BYTES)
        cipher.auth_tag = File.binread(@path, TAG_BYTES, file.size - TAG_BYTES)
        cipher.auth_data = MAGIC + header
        copy(file, plain, cipher, remaining)
        JSON.parse(header, symbolize_names: true)
      end
    rescue OpenSSL::Cipher::CipherError, JSON::ParserError
      raise Invalid, 'archive is damaged or the key is wrong'
    end

    def copy(file, plain, cipher, remaining)
      while remaining.positive?
        chunk = file.read([remaining, CHUNK_BYTES].min)
        plain.write(cipher.update(chunk))
        remaining -= chunk.bytesize
      end
      plain.write(cipher.final)
    end

    def verified_manifest(plain, header)
      tables = Hash.new { |hash, table| hash[table] = { rows: 0, digest: Digest::SHA256.new } }
      stored = Hash.new { |hash, id| hash[id] = { bytes: 0, digest: Digest::SHA256.new } }
      manifest = nil
      each_line(plain) do |kind, name, body|
        raise Invalid, 'records after the manifest' if manifest

        case kind
        when 'r' then count(tables[name], body)
        when 'b' then count_blob(stored[name], body)
        when 'm' then manifest = JSON.parse(name, symbolize_names: true)
        else raise Invalid, 'unknown record'
        end
      end
      raise Invalid, 'manifest is missing' unless manifest

      Manifest.verify!(manifest, header: header, tables: tables, blobs: stored)
    rescue JSON::ParserError, KeyError, ArgumentError
      raise Invalid, 'archive is malformed'
    end

    def count(entry, json)
      entry[:rows] += 1
      entry[:digest].update(json).update("\n")
    end

    def count_blob(entry, base64)
      data = Base64.strict_decode64(base64)
      entry[:bytes] += data.bytesize
      entry[:digest].update(data)
    end

    def records(plain, wanted)
      Enumerator.new do |rows|
        each_line(plain) { |kind, name, body| rows << [name, body] if kind == wanted }
      end
    end

    def blobs(plain)
      Enumerator.new do |chunks|
        records(plain, 'b').each { |id, base64| chunks << [id, Base64.strict_decode64(base64)] }
      end
    end

    def each_line(plain)
      plain.rewind
      gzip = Zlib::GzipReader.new(plain, external_encoding: Encoding::UTF_8)
      gzip.each_line { |line| yield line.chomp.split("\t", 3) }
    ensure
      # Releases zlib without closing the file, which is read more than once.
      gzip&.finish
    end
  end
end
