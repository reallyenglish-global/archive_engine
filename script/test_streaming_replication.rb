# frozen_string_literal: true

require 'active_record'
require 'rails'
require 'active_support/core_ext/numeric/time'
require 'active_support/core_ext/numeric/bytes'
require 'active_support/core_ext/string/filters'
require 'timeout'
require 'tmpdir'
require_relative '../app/services/archive_engine/replication_guard'

# Minimal host model for exercising the guard outside Rails.
class ApplicationRecord < ActiveRecord::Base
  self.abstract_class = true
end

# Run outside Rails: never inherit application or libpq connection settings.
ENV.delete_if { |key, _| key.start_with?('PG') || key == 'DATABASE_URL' }

require_relative '../app/models/archive_run'
require_relative '../app/services/archive_engine/nightly_run'
require_relative '../db/migrate/20261229110000_create_archive_runs'

Rails.logger = Logger.new($stdout)

ProbeRun = Class.new(ArchiveEngine::NightlyRun) do
  def self.window?(_now) = true
  def self.night(_now) = Date.new(2026, 1, 1)

  private

  def log_name = 'probe'

  def advanced?(_deadline)
    save_checkpoint(cursor_id: @run.cursor_id + 1)
    false
  end
end

def check_nightly(run, lagging:)
  ProbeRun.new(run: run).call(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30)
  run.reload
  raise 'Lease not released' if run.leased_until
  raise 'Unexpected stop' if run.stopped_reason
  raise 'Incorrect lag marker' unless run.unhealthy_since.present? == lagging
  raise 'Unexpected cursor' unless run.cursor_id == (lagging ? 0 : 1)

  puts "PASS nightly #{lagging ? 'deferred' : 'resumed'}"
end

CrashingRun = Class.new(ProbeRun) do
  private

  def advanced?(_deadline)
    ArchiveRun.transaction do
      save_checkpoint(cursor_id: 99)
      exit! 42 # Simulate worker death before commit, bypassing lease cleanup.
    end
  end
end

def crash_worker(run, primary, socket)
  ApplicationRecord.connection_pool.disconnect!
  pid = fork do
    connect(primary, socket, 55_431)
    CrashingRun.new(run: run).call(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30)
  ensure
    exit! 1
  end
  worker = Process.detach(pid)
  unless worker.join(15)
    Process.kill('KILL', pid)
    worker.join
    raise 'Worker timed out'
  end
  raise 'Worker did not reach the checkpoint' unless worker.value.exitstatus == 42

  connect(primary, socket, 55_431)
end

def check_crash_recovery(primary, socket)
  run = ArchiveRun.create!(name: 'crash', scope_type: 'Probe', paused: false, units_per_night: 10)
  crash_worker(run, primary, socket)
  lease = run.reload.leased_until
  raise 'Expected an abandoned lease' unless lease&.future?
  raise 'Uncommitted cursor survived' unless run.cursor_id.zero?

  acquired = ProbeRun.new(run: run).call(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30)
  raise 'Active lease was stolen' if acquired || run.reload.leased_until != lease || !run.cursor_id.zero?

  run.update!(leased_until: 1.second.ago)
  check_nightly(run, lagging: false)
  puts 'PASS: worker crash rolls back checkpoint, blocks early retry and resumes after lease expiry'
end

def start_server(path, socket, port)
  raise 'Unsafe temporary path' unless socket.match?(%r{\A[/a-zA-Z0-9_.-]+\z})

  system('pg_ctl', '-D', path, '-l', "#{path}.log", '-o', "-h '' -k #{socket} -p #{port}", '-w', 'start', exception: true)
  begin
    yield
  ensure
    system('pg_ctl', '-D', path, '-m', 'fast', '-w', 'stop', exception: true)
  end
end

def connect(path, socket, port)
  ApplicationRecord.establish_connection(adapter: 'postgresql', host: socket, port: port, database: 'postgres')
  db = ApplicationRecord.connection
  raise 'Unexpected database cluster' unless File.identical?(db.select_value('SHOW data_directory'), path)

  db
end

def check(expected)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
  loop do
    actual = ArchiveEngine::ReplicationGuard.new.reason
    break if actual == expected
    raise "Expected #{expected.inspect}, got #{actual.inspect}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    sleep 0.1
  end
  puts "PASS: #{expected || 'healthy'}"
end

def induce_lag(primary, standby, socket)
  connect(standby, socket, 55_432).execute('SELECT pg_wal_replay_pause()')
  db = connect(primary, socket, 55_431)
  # Force a write before each segment switch, even on an idle primary.
  6.times do
    db.execute("SELECT pg_create_restore_point('guard_probe')")
    db.execute('SELECT pg_switch_wal()')
  end
  check('replica_lag')
  db.select_value('SELECT pg_current_wal_lsn()::text')
end

def resume_replay(standby, socket, target)
  replica = connect(standby, socket, 55_432)
  replica.execute('SELECT pg_wal_replay_resume()')
  wait_for_replay(replica, target)
end

def wait_for_replay(replica, target)
  caught_up = "SELECT pg_last_wal_replay_lsn() >= #{replica.quote(target)}::pg_lsn"
  Timeout.timeout(15) { sleep 0.1 until replica.select_value(caught_up) }
end

def check_recovery(db, primary, standby, socket)
  CreateArchiveRuns.new.exec_migration(db, :up)
  run = ArchiveRun.create!(name: 'probe', scope_type: 'Probe', paused: false, units_per_night: 10)
  target = induce_lag(primary, standby, socket)
  check_nightly(run, lagging: true)
  resume_replay(standby, socket, target)
  connect(primary, socket, 55_431)
  check(nil)
  check_nightly(run, lagging: false)
end

def retry_after_reconnect(primary, standby, socket, run)
  target = ApplicationRecord.connection.select_value('SELECT pg_current_wal_lsn()::text')
  start_server(standby, socket, 55_432) do
    wait_for_replay(connect(standby, socket, 55_432), target)
    connect(primary, socket, 55_431)
    check(nil)
    check_nightly(run, lagging: false)
  end
end

Dir.mktmpdir('guard') do |socket|
  primary = File.join(socket, 'primary')
  standby = File.join(socket, 'standby')
  system('initdb', '-D', primary, '-A', 'trust', '--no-sync', exception: true)
  start_server(primary, socket, 55_431) do
    connect(primary, socket, 55_431)
    check('no_replica')
    system('pg_basebackup', '-h', socket, '-p', '55431', '-D', standby, '-R', '-X', 'stream', '-c', 'fast', exception: true)
    start_server(standby, socket, 55_432) do
      connect(standby, socket, 55_432)
      check('not_primary')
      db = connect(primary, socket, 55_431)
      check(nil)
      db.execute("SELECT pg_create_physical_replication_slot('guard_probe')")
      check('slot_inactive')
      db.execute("SELECT pg_drop_replication_slot('guard_probe')")
      check(nil)

      check_recovery(db, primary, standby, socket)
      check_crash_recovery(primary, socket)
    end
    check('no_replica')
    disconnected = ArchiveRun.create!(name: 'disconnected', scope_type: 'Probe', paused: false, units_per_night: 10)
    check_nightly(disconnected, lagging: true)
    retry_after_reconnect(primary, standby, socket, disconnected)
  end
end
