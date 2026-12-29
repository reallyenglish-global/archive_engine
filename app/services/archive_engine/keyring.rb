# frozen_string_literal: true

require 'openssl'

module ArchiveEngine
  # Master keys, found by fingerprint. Every archive has its own data key, which
  # is stored on the receipt encrypted with one of these. Changing the master
  # key therefore rewrites receipts, never archives.
  class Keyring
    KEY_BYTES = 32
    NONCE_BYTES = 12
    TAG_BYTES = 16

    # @param current [String] name of the variable holding the base64 key in use
    # @param old [String] name of an optional comma-separated list of earlier keys
    def self.from_env(current, old: nil)
      names = [ENV.fetch(current), *ENV.fetch(old.to_s, '').split(',')]
      new(names.map { |text| Base64.strict_decode64(text.strip) })
    end

    # @param keys [Array<String>] 32 random bytes each. The first one wraps new archives.
    def initialize(keys)
      raise Invalid, 'a 32-byte binary key is required' unless keys.any? && keys.all? { |key| self.class.key?(key) }

      @keys = keys.index_by { |key| self.class.fingerprint(key) }
      @current = self.class.fingerprint(keys.first)
    end

    attr_reader :current

    def self.key?(key)
      key.is_a?(String) && key.bytesize == KEY_BYTES
    end

    # Identifies a key without revealing it.
    def self.fingerprint(key)
      OpenSSL::HMAC.hexdigest('SHA256', key, 'archive-engine-master-key')[0, 16]
    end

    def include?(fingerprint)
      @keys.key?(fingerprint)
    end

    # @param context [String] binds the result to one archive, so a wrapped key
    #   cannot be moved to another receipt
    def wrap(data_key, context:)
      cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
      cipher.key = @keys.fetch(@current)
      nonce = cipher.random_iv
      cipher.auth_data = context
      nonce + cipher.update(data_key) + cipher.final + cipher.auth_tag
    end

    def unwrap(wrapped, fingerprint:, context:)
      unless wrapped.is_a?(String) && wrapped.bytesize == NONCE_BYTES + KEY_BYTES + TAG_BYTES
        raise Invalid, 'invalid wrapped key length'
      end

      key = @keys[fingerprint] or raise Invalid, 'archive was written with an unknown key'
      cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
      cipher.key = key
      cipher.iv = wrapped.byteslice(0, NONCE_BYTES)
      cipher.auth_tag = wrapped.byteslice(-TAG_BYTES, TAG_BYTES)
      cipher.auth_data = context
      cipher.update(wrapped.byteslice(NONCE_BYTES...-TAG_BYTES)) + cipher.final
    rescue OpenSSL::Cipher::CipherError, ArgumentError
      raise Invalid, 'the data key of this archive cannot be opened'
    end
  end
end
