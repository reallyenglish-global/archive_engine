# frozen_string_literal: true

module ArchiveEngine
  # Puts archived rows into a temporary table for a restore to read from.
  module StagedRows
    BATCH = 500

    module_function

    # Rows travel as one bound value. Query text is copied into logs and error
    # reports, and it must never hold learner data.
    # @param rows [Enumerable<Array(String, String)>] table name and row JSON
    def fill(db, rows)
      db.execute('DROP TABLE IF EXISTS pg_temp.archived_rows')
      db.execute('CREATE TEMP TABLE archived_rows (source text NOT NULL, data jsonb NOT NULL) ON COMMIT DROP')
      rows.each_slice(BATCH) do |batch|
        payload = "[#{batch.map { |table, json| %({"source":#{table.to_json},"data":#{json}}) }.join(',')}]"
        # Bound values still reach the debug log.
        ActiveRecord::Base.logger.silence { db.exec_query(INSERT, 'Archive rows', [payload]) }
      end
      db.execute('ANALYZE archived_rows')
    end

    INSERT = <<~SQL.squish
      INSERT INTO archived_rows (source, data)
      SELECT source, data FROM jsonb_to_recordset($1::jsonb) AS t(source text, data jsonb)
    SQL
  end
end
