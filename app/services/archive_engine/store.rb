# frozen_string_literal: true

module ArchiveEngine
  # Keeps archives in an Active Storage service and records a receipt for each.
  # Verification downloads the stored object again: a good local file proves
  # nothing about what was stored.
  class Store
    # @param keyring [Keyring]
    # @param application [String] written into the clear-text header
    def initialize(service_name:, keyring:, application:, max_bytes: 1.gigabyte, persistence: Persistence::Postgres.new)
      @persistence = persistence
      @service = ActiveStorage::Blob.services.fetch(service_name)
      @service_name = service_name
      @keyring = keyring
      @application = application
      @max_bytes = max_bytes
    end

    # Read-only snapshot. Presence alone never establishes integrity.
    def reconcile(receipt, stale_before:)
      receipt = @persistence.fetch(receipt.id)
      state = reconciliation_guard(receipt, stale_before)
      return state if state

      exists = @service.exist?(receipt.object_key)
      current = @persistence.fetch(receipt.id)
      state = reconciliation_guard(current, stale_before)
      return state if state
      return :in_progress if current.object_key != receipt.object_key || current.verified_at != receipt.verified_at
      return :missing unless exists

      receipt.verified_at ? :present : :uncommitted
    end

    # Yields the receipt inside the transaction that marks it verified, so the
    # caller's own bookkeeping commits or rolls back with it.
    # @param scope [Scope]
    # @return [ArchiveReceipt] a verified receipt
    def archive(scope, expected_selection: nil, &)
      # Left by an interrupted attempt. Its object, if any, stays traceable.
      @persistence.cancel_pending(scope)
      object_key = "archives/#{scope.scope_type}/#{scope.scope_id}/#{SecureRandom.uuid}"
      data_key = SecureRandom.random_bytes(Keyring::KEY_BYTES)
      receipt = @persistence.create(
        scope_type: scope.scope_type, scope_id: scope.scope_id, subject_user_id: scope.subject_user_id,
        format: ArchiveFile::FORMAT, service_name: @service_name, object_key: object_key,
        key_fingerprint: @keyring.current, wrapped_data_key: @keyring.wrap(data_key, context: object_key)
      )
      upload(receipt, scope, data_key, expected_selection)
      verify!(receipt, &)
      receipt
    end

    # Yields the stored archive after checking it against its receipt.
    # @yieldparam [ArchiveFile]
    def with_archive(receipt)
      raise Invalid, 'archive was erased' if receipt.erased_at || receipt.wrapped_data_key.nil?
      raise Invalid, 'archive is in another service' unless receipt.service_name == @service_name
      raise Invalid, 'archive has an unknown format' unless receipt.format == ArchiveFile::FORMAT

      data_key = @keyring.unwrap(receipt.wrapped_data_key, fingerprint: receipt.key_fingerprint, context: receipt.object_key)
      Dir.mktmpdir('archive') do |directory|
        path = File.join(directory, 'archive')
        download!(receipt, path)

        yield ArchiveFile.new(path: path, data_key: data_key)
      end
    end

    # Moves one receipt to the master key in use. The stored object is untouched.
    def rewrap!(receipt)
      receipt.with_lock do
        raise Invalid, 'archive was erased' if receipt.wrapped_data_key.nil?

        data_key = @keyring.unwrap(receipt.wrapped_data_key, fingerprint: receipt.key_fingerprint, context: receipt.object_key)
        receipt.update!(key_fingerprint: @keyring.current, wrapped_data_key: @keyring.wrap(data_key, context: receipt.object_key))
      end
    end

    # Makes one archive unreadable for good, for erasing a learner. The key goes
    # first, which is enough even where the bucket keeps old object versions.
    # Removing the object can fail and be repeated. Nothing calls this yet.
    def erase!(receipt)
      raise Invalid, 'archive is in another service' unless receipt.service_name == @service_name

      receipt.with_lock { receipt.update!(wrapped_data_key: nil, erased_at: receipt.erased_at || Time.current) }
      @service.delete(receipt.object_key)
      receipt
    end

    private

    def reconciliation_guard(receipt, stale_before)
      return :inactive if receipt.cancelled_at || receipt.erased_at
      return :wrong_service unless receipt.service_name == @service_name

      :in_progress if !receipt.verified_at && receipt.updated_at >= stale_before
    end

    def download!(receipt, path)
      remaining = receipt.byte_size
      mismatch = 'stored archive differs from its receipt'
      raise Invalid, mismatch unless remaining&.positive? && /\A[0-9a-f]{64}\z/.match?(receipt.sha256)

      digest = Digest::SHA256.new
      File.open(path, 'wb', 0o600) do |file|
        @service.download(receipt.object_key) do |chunk|
          raise Invalid, mismatch if chunk.bytesize > remaining

          remaining -= file.write(chunk)
          digest.update(chunk)
        end
      end
      raise Invalid, mismatch unless remaining.zero? && digest.hexdigest == receipt.sha256
    end

    def upload(receipt, scope, data_key, expected_selection)
      Dir.mktmpdir('archive') do |directory|
        path = File.join(directory, 'archive')
        header = { application: @application, key_fingerprint: receipt.key_fingerprint }
        result = ArchiveFile.new(path: path, data_key: data_key)
                            .write(scope, header: header, max_bytes: @max_bytes, expected_selection: expected_selection)
        receipt.update!(contents(result))
        File.open(path, 'rb') { |file| @service.upload(receipt.object_key, file, checksum: Digest::MD5.file(path).base64digest) }
        receipt.update!(uploaded_at: Time.current)
      end
    end

    def contents(manifest)
      tables = manifest.fetch(:tables)
      manifest.slice(:byte_size, :sha256, :selection_sha256, :schema_sha256, :snapshot_at)
              .merge(tables: tables, rows_count: tables.values.sum { |t| t[:rows] }, units_count: tables.values.sum { |t| t[:units] })
    end

    def verify!(receipt, &)
      started = Time.current
      readback!(receipt)
      @persistence.commit(receipt, started, &)
    rescue Invalid, ActiveStorage::Error => e
      receipt.archive_checks.create!(kind: 'readback', outcome: 'failed', error_class: e.class.name,
                                     started_at: started, finished_at: Time.current)
      raise
    end

    def readback!(receipt)
      with_archive(receipt) do |archive|
        archive.read do |manifest, _rows, _blobs|
          same = manifest.values_at(:scope_type, :scope_id, :selection_sha256) ==
                 [receipt.scope_type, receipt.scope_id, receipt.selection_sha256]
          raise Invalid, 'stored archive differs from its receipt' unless same
        end
      end
    end
  end
end
