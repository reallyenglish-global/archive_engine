# frozen_string_literal: true

require 'active_record'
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
  caught_up = "SELECT pg_last_wal_replay_lsn() >= #{replica.quote(target)}::pg_lsn"
  Timeout.timeout(15) { sleep 0.1 until replica.select_value(caught_up) }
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

      target = induce_lag(primary, standby, socket)
      resume_replay(standby, socket, target)
      connect(primary, socket, 55_431)
      check(nil)
    end
    check('no_replica')
  end
end
