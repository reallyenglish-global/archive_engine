# frozen_string_literal: true

module ArchiveEngine
  # Proves that a stored archive can be loaded: its rows go into copies of the
  # tables in a schema of their own and are compared with the archive one by
  # one. The schema never outlives the transaction and the application's own
  # tables are only read for their definition. The result is an ArchiveCheck.
  #
  # Materialize embedded files privately and verify them independently of the stream.
  class IsolatedRestore
    STATEMENT_TIMEOUT_MS = 60_000
    LOCK_TIMEOUT = '2s'

    def initialize(store, statement_timeout_ms: STATEMENT_TIMEOUT_MS)
      unless statement_timeout_ms.is_a?(Integer) && statement_timeout_ms.between?(1, 2_147_483_647)
        raise ArgumentError, 'invalid statement timeout in milliseconds'
      end

      @statement_timeout_ms = statement_timeout_ms
      @store = store
    end

    # @return [ArchiveCheck] passed or failed, with counts per table
    def call(receipt)
      started = Time.current
      schema = "archive_restore_#{receipt.id}"
      tables = nil
      @store.with_archive(receipt) do |archive|
        archive.read do |manifest, rows, blobs|
          tables = load(schema, manifest, rows)
          restore_files(manifest, blobs)
        end
      end
      record(receipt, schema, started, tables: tables, outcome: tables.values.all? { |t| t[:different].zero? } ? 'passed' : 'failed')
    rescue Invalid, ActiveStorage::Error, ActiveRecord::StatementInvalid => e
      # The class only: a database message can contain learner data.
      record(receipt, schema, started, outcome: 'failed', error_class: e.class.name)
    end

    private

    def restore_files(manifest, blobs)
      return if manifest.fetch(:blobs).empty? # Stream validation still rejects undeclared files.

      Dir.mktmpdir('archive-blobs') do |dir|
        paths = {}
        manifest.fetch(:blobs).each_with_index do |entry, index|
          path = File.join(dir, index.to_s)
          File.binwrite(path, '')
          paths[entry.fetch(:id).to_s] = path
        end
        blobs.each do |id, chunk|
          path = paths.fetch(id.to_s) { raise Invalid, 'unexpected file' }
          File.open(path, 'ab') { |io| io.write(chunk) }
        end
        expected = paths.values.map { |path| File.basename(path) }
        raise Invalid, 'unexpected restored files' unless Dir.children(dir).sort == expected.sort

        restored = paths.transform_values { |path| { bytes: File.size(path), digest: Digest::SHA256.file(path) } }
        Manifest.verify_blobs!(manifest, restored)
      end
    rescue SystemCallError, IOError
      raise Invalid, 'cannot verify restored files'
    end

    def record(receipt, schema, started, **result)
      receipt.archive_checks.create!(kind: 'isolated_restore', target: schema, started_at: started, finished_at: Time.current, **result)
    end

    def load(schema, manifest, rows)
      result = nil
      ApplicationRecord.transaction(requires_new: true) do
        @db = ApplicationRecord.connection
        @db.execute("SET LOCAL statement_timeout = #{@statement_timeout_ms}")
        @db.execute("SET LOCAL lock_timeout = '#{LOCK_TIMEOUT}'")
        @db.execute("CREATE SCHEMA #{schema}")
        StagedRows.fill(@db, rows)
        result = manifest.fetch(:tables).to_h { |table, entry| [table, restore(schema, table.to_s, entry)] }
        # Nothing of the proof is kept, whatever it found.
        raise ActiveRecord::Rollback
      end
      result
    end

    def restore(schema, table, entry)
      raise Invalid, 'archive names an unusable table' unless Scope::NAME.match?(table)

      archived = entry.fetch(:columns)
      current = @db.columns(table).map(&:name)
      raise Invalid, "#{table} lost a column since the archive" if (archived - current).any?

      target = "#{schema}.#{@db.quote_table_name(table)}"
      @db.execute("CREATE TABLE #{target} (LIKE public.#{@db.quote_table_name(table)})")
      # Columns that were left out or added later would only hold NULL.
      (current - archived).each { |name| @db.execute("ALTER TABLE #{target} DROP COLUMN #{@db.quote_column_name(name)}") }
      compare(target, table, entry.fetch(:rows))
    end

    def compare(target, table, expected)
      source = @db.quote(table)
      restored = @db.exec_update(<<~SQL.squish)
        INSERT INTO #{target}
        SELECT r.* FROM archived_rows a CROSS JOIN LATERAL jsonb_populate_record(NULL::#{target}, a.data) r
        WHERE a.source = #{source}
      SQL
      # Every restored row must be one archived row, and the other way round.
      same = @db.select_value(<<~SQL.squish)
        SELECT count(*) FROM (
          SELECT data, count(*) AS copies FROM archived_rows WHERE source = #{source} GROUP BY data
        ) a JOIN (
          SELECT to_jsonb(t) AS data, count(*) AS copies FROM #{target} t GROUP BY 1
        ) r USING (data, copies)
      SQL
      distinct = @db.select_value("SELECT count(DISTINCT data) FROM archived_rows WHERE source = #{source}")
      { expected: expected, restored: restored, different: (expected - restored).abs + (distinct - same) }
    end
  end
end
