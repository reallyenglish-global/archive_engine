# frozen_string_literal: true

# The application the engine is tested in: learners take courses, a course
# collects events, and old events are folded into snapshots.
class Learner < ApplicationRecord; end
class Course < ApplicationRecord; end
class Event < ApplicationRecord; end
class Snapshot < ApplicationRecord; end

# The events of one course. A snapshot weighs as many units as it holds events.
class CourseEventsScope < ArchiveEngine::Scope
  def initialize(course_id)
    super()
    @scope_id = course_id
  end

  def scope_type = 'course_events'
  def subject_user_id = Course.where(id: scope_id).pick(:learner_id)
  def selections = { 'events' => "t.course_id = #{scope_id}", 'snapshots' => "t.course_id = #{scope_id}" }
  def units(table) = table == 'snapshots' ? 'jsonb_array_length(t.events)' : nil

  def validate!(db)
    raise ArchiveEngine::Invalid, 'course not found' unless db.select_value("SELECT 1 FROM courses WHERE id = #{scope_id}")
  end
end

# A second kind of scope, to show the engine knows nothing about events: one
# learner's own row without its email, their courses, and files.
class LearnerScope < ArchiveEngine::Scope
  attr_accessor :files, :complete, :excluded

  def initialize(learner_id)
    super()
    @scope_id = learner_id
    @files = {}
  end

  def scope_type = 'learner'
  def subject_user_id = scope_id
  def selections = { 'learners' => "t.id = #{scope_id}", 'courses' => "t.learner_id = #{scope_id}" }
  def excluded_columns = { 'learners' => %w[email] }
  def excluded_tables = excluded || []
  def complete? = complete

  def validate!(db)
    raise ArchiveEngine::Invalid, 'learner not found' unless db.select_value("SELECT 1 FROM learners WHERE id = #{scope_id}")
  end

  # Lazy, and fails when read while the snapshot is still open.
  def blobs(_db)
    files.map do |id, data|
      [id, Enumerator.new do |chunks|
        raise 'file read inside the snapshot' if ApplicationRecord.connection.transaction_open?

        data.each_char.each_slice(3) { |slice| chunks << slice.join }
      end]
    end
  end
end

# A nightly job over every course, one course per step, open from 22:00 UTC.
class CourseEventsRun < ArchiveEngine::NightlyRun
  def self.window?(now) = now.utc.hour >= 22
  def self.night(now) = now.utc.to_date

  def initialize(run:, store:, guard:)
    super(run: run, guard: guard)
    @store = store
  end

  private

  def log_name = 'course_events'

  def advanced?(_deadline)
    id = Course.where('id > ?', @run.cursor_id).order(:id).pick(:id)
    return stop('complete') if id.nil?

    archive(id)
    true
  end

  def archive(id)
    @store.archive(CourseEventsScope.new(id)) { |receipt| charge(receipt, cursor_id: id) }
  rescue LeaseLost
    raise
  rescue StandardError => e
    @run.reload
    failed(e, id)
    save_checkpoint(cursor_id: id) # This example skips logged failures.
  end
end
