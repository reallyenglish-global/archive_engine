# frozen_string_literal: true

# State of the scheduled archive jobs. Turtle created this table before the
# engine did, so an existing table is left as it is.
class CreateArchiveRuns < ActiveRecord::Migration[8.1]
  def change
    # One row per scheduled archive job, created by an operator. Pause, budget
    # and cursor are read before every scope, so they change without a deploy.
    create_table :archive_runs, if_not_exists: true do |t|
      t.string :name, null: false
      t.string :scope_type, null: false
      t.bigint :cursor_id, null: false, default: 0
      t.bigint :single_until_id, null: false, default: 0
      t.datetime :cursor_moved_at
      t.bigint :units_per_night, null: false
      t.bigint :bytes_per_night
      t.date :night
      t.bigint :night_units, null: false, default: 0
      t.bigint :night_bytes, null: false, default: 0
      t.integer :night_failures, null: false, default: 0
      # A new run does nothing until an operator resumes it.
      t.boolean :paused, null: false, default: true
      t.string :stopped_reason
      t.datetime :unhealthy_since
      t.datetime :leased_until
      t.timestamps

      t.index :name, unique: true
      t.check_constraint 'units_per_night > 0', name: 'archive_run_units_per_night'
      t.check_constraint 'bytes_per_night IS NULL OR bytes_per_night > 0', name: 'archive_run_bytes_per_night'
    end
  end
end
