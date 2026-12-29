# frozen_string_literal: true

module ArchiveEngine
  # Reads the rows of a scope from one moment, in a transaction that cannot
  # write, a bounded number at a time.
  class Selection
    # Counts what would be written without keeping it.
    class Discard
      def write(data)
        data.bytesize
      end
    end

    def initialize(scope, statement_timeout: ArchiveFile::STATEMENT_TIMEOUT)
      @scope = scope
      @statement_timeout = statement_timeout
    end

    # @return [Hash] the manifest the archive would have, without writing one
    def preview
      each(Discard.new)
    end

    # Writes every record to the output, manifest last.
    # @return [Hash] manifest
    def each(output, expected: nil)
      # Taken before the first read, so it is never later than the rows.
      taken_at = Time.now.utc
      tables, schema, files = snapshot do |db|
        @db = db
        check_names!
        @scope.validate!(db)
        refuse_unclassified! if @scope.complete?
        [@scope.selections.keys.index_with { |table| dump(table, output) }, schema_digest, @scope.blobs(db).to_a]
      end
      # Files are read after the transaction has ended.
      manifest = Manifest.build(@scope, schema: schema, tables: tables, blobs: dump_blobs(output, files), snapshot_at: taken_at)
      raise Invalid, 'selection changed since the preview' if expected && expected != manifest[:selection_sha256]

      output.write("m\t#{JSON.generate(manifest)}\n")
      manifest
    end

    private

    # Every table is read from the same moment, and the database refuses writes.
    def snapshot
      db = ApplicationRecord.connection
      raise Invalid, 'cannot run inside another transaction' if db.transaction_open?

      ApplicationRecord.transaction(isolation: :repeatable_read) do
        db.execute('SET TRANSACTION READ ONLY')
        db.execute("SET LOCAL statement_timeout = #{db.quote(@statement_timeout)}")
        db.uncached { yield db }
      end
    end

    def check_names!
      names = @scope.selections.keys + @scope.excluded_columns.keys + [@scope.scope_type]
      raise Invalid, 'scope has an unusable table or type name' unless names.all? { |name| Scope::NAME.match?(name) }
    end

    def refuse_unclassified!
      known = @scope.selections.keys + @scope.excluded_tables + %w[schema_migrations ar_internal_metadata]
      unknown = @db.tables - known
      raise Invalid, "neither selected nor excluded: #{unknown.sort.join(', ')}" if unknown.any?
    end

    def columns(table)
      @db.columns(table).map(&:name) - @scope.excluded_columns.fetch(table, [])
    end

    def dump(table, output)
      entry = { rows: 0, units: 0, digest: Digest::SHA256.new, columns: columns(table) }
      cursor(query(table)) do |json, units|
        output.write("r\t#{table}\t#{json}\n")
        entry[:rows] += 1
        entry[:units] += units
        entry[:digest].update(json).update("\n")
      end
      entry
    end

    def query(table)
      removed = @scope.excluded_columns.fetch(table, []).map { |name| @db.quote(name) }.join(', ')
      # Without a primary key, rows are ordered by their own text (column 1).
      order = @scope.order(table) || @db.primary_key(table)&.then { |key| "t.#{@db.quote_column_name(key)}" } || '1'
      <<~SQL.squish
        SELECT (to_jsonb(t) - ARRAY[#{removed}]::text[])::text, (#{@scope.units(table) || 1})::bigint
        FROM public.#{@db.quote_table_name(table)} t WHERE (#{@scope.selections.fetch(table)}) ORDER BY #{order}
      SQL
    end

    # A server-side cursor keeps memory bounded however long the history is.
    def cursor(sql, &)
      name = "archive_#{SecureRandom.hex(8)}"
      @db.execute("DECLARE #{name} NO SCROLL CURSOR FOR #{sql}")
      loop do
        rows = @db.select_rows("FETCH FORWARD #{ArchiveFile::FETCH_ROWS} FROM #{name}")
        break if rows.empty?

        rows.each(&)
      end
      # After a failure the rollback closes it; CLOSE would hide the real error.
      @db.execute("CLOSE #{name}")
    end

    def dump_blobs(output, files)
      files.map do |id, chunks|
        digest = Digest::SHA256.new
        bytes = 0
        chunks.each do |chunk|
          output.write("b\t#{id}\t#{Base64.strict_encode64(chunk)}\n")
          digest.update(chunk)
          bytes += chunk.bytesize
        end
        { id: id, bytes: bytes, sha256: digest.hexdigest }
      end
    end

    def schema_digest
      contract = @scope.selections.keys.sort.map do |table|
        kept = columns(table)
        [table, @db.columns(table).select { |column| kept.include?(column.name) }.map { |c| [c.name, c.sql_type, c.null] }]
      end
      Digest::SHA256.hexdigest(JSON.generate(contract))
    end
  end
end
