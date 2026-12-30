# frozen_string_literal: true

module ArchiveEngine
  # The last record of an archive: what it holds, without any row data.
  module Manifest
    module_function

    # @param tables [Hash] per table: :rows, :units, :digest and :columns
    # @param blobs [Array<Hash>] :id, :bytes and :sha256
    # @param snapshot_at [Time] not later than the moment the rows were read
    def build(scope, schema:, tables:, blobs:, snapshot_at:)
      summary = tables.to_h do |table, entry|
        [table, { rows: entry[:rows], units: entry[:units], sha256: entry[:digest].hexdigest, columns: entry[:columns] }]
      end
      {
        format: ArchiveFile::FORMAT, scope_type: scope.scope_type, scope_id: scope.scope_id,
        subject_user_id: scope.subject_user_id, snapshot_at: snapshot_at.iso8601(6),
        schema_sha256: schema, selection_sha256: selection(scope.scope_type, scope.scope_id, schema, summary),
        tables: summary, blobs: blobs,
        excluded_tables: scope.complete? ? scope.excluded_tables : nil, excluded_columns: scope.excluded_columns
      }
    end

    # One digest of every selected row. Two selections are the same rows with
    # the same values exactly when this is equal.
    def selection(scope_type, scope_id, schema, tables)
      rows = tables.sort_by { |table, _| table.to_s }.map { |table, entry| [table, entry.fetch(:rows), entry.fetch(:sha256)] }
      Digest::SHA256.hexdigest(JSON.generate([scope_type, scope_id, schema, rows]))
    end

    # Compares the manifest with what was actually counted in the file.
    # @return [Hash] the manifest
    def verify!(manifest, header:, tables:, blobs:)
      identity = manifest.values_at(:format, :scope_type, :scope_id)
      raise Invalid, 'manifest does not belong to this archive' unless identity == header.values_at(:format, :scope_type, :scope_id)

      verify_tables!(manifest, tables)
      verify_blobs!(manifest, blobs)
      expected = selection(manifest[:scope_type], manifest[:scope_id], manifest.fetch(:schema_sha256), manifest.fetch(:tables))
      raise Invalid, 'selection digest does not match' unless expected == manifest.fetch(:selection_sha256)

      manifest
    end

    def verify_tables!(manifest, tables)
      declared = manifest.fetch(:tables)
      raise Invalid, 'rows of a table that is not in the manifest' if (tables.keys - declared.keys.map(&:to_s)).any?

      declared.each do |table, expected|
        found = tables.fetch(table.to_s) { { rows: 0, digest: Digest::SHA256.new } }
        next if expected.values_at(:rows, :sha256) == [found[:rows], found[:digest].hexdigest]

        raise Invalid, "#{table} do not match the manifest"
      end
    end

    def verify_blobs!(manifest, blobs)
      declared = manifest.fetch(:blobs).to_h { |blob| [blob.fetch(:id).to_s, blob.values_at(:bytes, :sha256)] }
      raise Invalid, 'duplicate file' unless declared.size == manifest.fetch(:blobs).size

      found = blobs.transform_values { |entry| [entry[:bytes], entry[:digest].hexdigest] }
      # A file of no bytes has no record at all.
      declared.each { |id, (bytes, _)| found[id] ||= [0, Digest::SHA256.hexdigest('')] if bytes.zero? }
      raise Invalid, 'files do not match the manifest' unless declared == found
    end
  end
end
