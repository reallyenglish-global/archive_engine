# frozen_string_literal: true

ENV['RAILS_ENV'] = 'test'
require_relative 'dummy/config/environment'
require 'active_support/testing/time_helpers'
require_relative 'support/application'

# A fresh database for every run: the engine's own migration, then the tables
# of the dummy application.
begin
  ActiveRecord::Base.connection.execute('DROP SCHEMA public CASCADE; CREATE SCHEMA public')
rescue ActiveRecord::NoDatabaseError
  ActiveRecord::Tasks::DatabaseTasks.create(ActiveRecord::Base.connection_db_config)
  ActiveRecord::Base.establish_connection
end
ActiveRecord::Migration.verbose = false
ActiveRecord::MigrationContext.new(ArchiveEngine::Engine.root.join('db/migrate').to_s).migrate
ActiveRecord::Schema.define do
  create_table(:learners) { |t| t.string :name, :email }
  create_table(:courses) { |t| t.bigint :learner_id, null: false }
  create_table :events do |t|
    t.bigint :course_id, null: false
    t.string :kind
    t.integer :duration
    t.jsonb :detail
  end
  create_table :snapshots do |t|
    t.bigint :course_id, null: false
    t.jsonb :events, null: false
  end
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random

  # Archives open their own transaction, so examples commit and clean up.
  config.after do
    ApplicationRecord.connection.execute(
      'TRUNCATE learners, courses, events, snapshots, archive_checks, archive_receipts, archive_runs RESTART IDENTITY CASCADE'
    )
    FileUtils.rm_rf(Rails.root.join('tmp/storage'))
  end
end
