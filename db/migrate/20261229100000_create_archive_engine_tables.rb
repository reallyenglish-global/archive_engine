# frozen_string_literal: true

# Tables of the archive engine. The engine writes them; the application only
# sets subject_user_id, expires_at and source_deleted_at.
class CreateArchiveEngineTables < ActiveRecord::Migration[8.1]
  def change
    create_receipts
    create_checks
  end

  private

  def create_receipts
    # One row per stored archive object. Receipts outlive the rows they describe,
    # so there is deliberately no foreign key to any business table.
    create_table :archive_receipts do |t|
      # What was archived. The app defines the scope types it supports.
      t.string :scope_type, null: false
      t.bigint :scope_id, null: false
      # The learner whose data is inside, when there is exactly one. Erasure
      # finds archives through this after the course or user row is gone.
      t.bigint :subject_user_id
      # Set when another system (REX) asked for this archive.
      t.string :request_ref

      # Where and how it is stored.
      t.string :format, null: false
      t.string :service_name, null: false
      t.string :object_key, null: false
      t.string :key_fingerprint, null: false
      # Data key of this one archive, encrypted with the key named above. This
      # is the only copy: without it the object cannot be read. NULL after erasure.
      t.binary :wrapped_data_key

      # What is inside. Filled before upload from the local read-back.
      t.bigint :byte_size
      t.string :sha256
      t.bigint :rows_count
      # Rows weighted by content: a snapshot counts every event it holds.
      t.bigint :units_count
      t.string :selection_sha256
      t.string :schema_sha256
      # { table => { rows:, units:, sha256:, columns: [] } }. Never row data.
      t.column :tables, connection.adapter_name == 'PostgreSQL' ? :jsonb : :json
      t.datetime :snapshot_at

      # Lifecycle. Each is set once.
      t.datetime :uploaded_at
      t.datetime :verified_at
      t.datetime :cancelled_at
      t.datetime :source_deleted_at
      t.datetime :erased_at
      t.datetime :expires_at
      t.timestamps

      t.index :object_key, unique: true
      t.index %i[scope_type scope_id]
      t.index :subject_user_id, where: 'subject_user_id IS NOT NULL'
      t.index :request_ref, where: 'request_ref IS NOT NULL'
      # At most one archive of the rows that are still online. Archives whose
      # rows were deleted online are permanent and accumulate beside it.
      receipt_constraints(t)
      t.check_constraint 'uploaded_at IS NULL OR (sha256 IS NOT NULL AND byte_size IS NOT NULL ' \
                         'AND rows_count IS NOT NULL AND units_count IS NOT NULL AND tables IS NOT NULL)',
                         name: 'archive_receipt_uploaded_has_contents'
      t.check_constraint 'verified_at IS NULL OR uploaded_at IS NOT NULL', name: 'archive_receipt_verified_was_uploaded'
      t.check_constraint 'source_deleted_at IS NULL OR verified_at IS NOT NULL', name: 'archive_receipt_deleted_was_verified'
      # The only copy of deleted rows can never be cancelled.
      t.check_constraint 'source_deleted_at IS NULL OR cancelled_at IS NULL', name: 'archive_receipt_deleted_not_cancelled'
      t.check_constraint 'erased_at IS NULL OR wrapped_data_key IS NULL', name: 'archive_receipt_erased_has_no_key'
    end
  end

  def create_checks
    # Every proof that an archive can be read, apart from the write itself.
    # Append-only: a failed check stays as evidence beside a later pass.
    create_table :archive_checks do |t|
      t.references :archive_receipt, null: false, foreign_key: true, index: false
      t.string :kind, null: false
      t.string :outcome, null: false
      # Schema or database the rows were restored into.
      t.string :target
      # { table => { expected:, restored:, different: } }. Never row data.
      t.column :tables, connection.adapter_name == 'PostgreSQL' ? :jsonb : :json
      t.string :error_class
      t.datetime :started_at, null: false
      t.datetime :finished_at, null: false
      t.datetime :created_at, null: false

      t.index %i[archive_receipt_id kind finished_at]
      t.check_constraint "kind IN ('readback', 'isolated_restore', 'source_compare', 'live_restore')", name: 'archive_check_kind'
      t.check_constraint "outcome IN ('passed', 'failed')", name: 'archive_check_outcome'
    end
  end

  def receipt_constraints(table)
    case connection.adapter_name
    when 'SQLite'
      table.index %i[scope_type scope_id], unique: true, name: 'index_archive_receipts_on_current', where: current_condition
      table.check_constraint "scope_type GLOB '[a-z]*' AND scope_type NOT GLOB '*[^a-z0-9_]*'", name: 'archive_receipt_scope_type'
      table.check_constraint "length(sha256) = 64 AND sha256 NOT GLOB '*[^0-9a-f]*'", name: 'archive_receipt_sha256'
    when 'Mysql2'
      table.virtual :current_slot, type: :integer, as: "CASE WHEN #{current_condition} THEN 1 ELSE NULL END", stored: true
      table.index %i[scope_type scope_id current_slot], unique: true, name: 'index_archive_receipts_on_current'
      table.check_constraint "REGEXP_LIKE(scope_type, '^[a-z][a-z0-9_]*$', 'c')", name: 'archive_receipt_scope_type'
      table.check_constraint "REGEXP_LIKE(sha256, '^[0-9a-f]{64}$', 'c')", name: 'archive_receipt_sha256'
    else
      table.index %i[scope_type scope_id], unique: true, name: 'index_archive_receipts_on_current',
                                           where: 'verified_at IS NOT NULL AND cancelled_at IS NULL AND source_deleted_at IS NULL AND erased_at IS NULL'

      table.check_constraint "scope_type ~ '^[a-z][a-z0-9_]*$'", name: 'archive_receipt_scope_type'
      table.check_constraint "sha256 IS NULL OR sha256 ~ '^[0-9a-f]{64}$'", name: 'archive_receipt_sha256'
    end
  end

  def current_condition
    'verified_at IS NOT NULL AND cancelled_at IS NULL AND source_deleted_at IS NULL AND erased_at IS NULL'
  end
end
