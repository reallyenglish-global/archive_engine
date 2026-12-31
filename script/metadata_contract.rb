# frozen_string_literal: true

require 'active_record'
require 'active_support/all'

ApplicationRecord = Class.new(ActiveRecord::Base) { self.abstract_class = true }

# Standalone contract harness.
module ArchiveEngine
  class Invalid < StandardError; end
end

require_relative '../app/models/archive_run'
require_relative '../app/models/archive_receipt'
require_relative '../app/models/archive_check'
require_relative '../app/services/archive_engine/persistence'
require_relative '../db/migrate/20261229100000_create_archive_engine_tables'
require_relative '../db/migrate/20261229110000_create_archive_runs'

config = if ENV['CONTRACT_MYSQL']
           { adapter: 'mysql2', host: '127.0.0.1', username: 'root', database: 'archive_engine_contract' }
         else
           { adapter: 'sqlite3', database: ':memory:' }
         end
ActiveRecord::Base.establish_connection(config)
abort unless ActiveRecord::Base.connection.tables.empty?
CreateArchiveEngineTables.new.migrate(:up)
CreateArchiveRuns.new.migrate(:up)
run, other = %w[first second].map { |name| ArchiveRun.create!(name:, scope_type: 'events', units_per_night: 1) }
raise unless run.with_lease? { raise if other.with_lease? { raise 'double lease' } }

receipt = ArchiveReceipt.create!(scope_type: 'events', scope_id: 1, format: 1, service_name: 'test',
                                 object_key: 'key', key_fingerprint: 'test', wrapped_data_key: 'test',
                                 uploaded_at: Time.current, sha256: 'a' * 64, rows_count: 1, units_count: 1,
                                 byte_size: 1, tables: {})
adapter = ArchiveEngine::Persistence::Sql.new
before = run.cursor_id
adapter.commit(receipt, Time.current) do
  run.update!(cursor_id: 1)
  raise ActiveRecord::Rollback
end
raise unless run.reload.cursor_id == before && receipt.reload.verified_at.nil?

adapter.commit(receipt, Time.current) { run.update!(cursor_id: 1) }
raise unless run.reload.cursor_id == 1 && receipt.reload.verified_at

begin
  adapter.commit(receipt, Time.current) { raise 'replayed' }
  raise 'accepted duplicate'
rescue ArchiveEngine::Invalid
  puts 'contract passed'
end
