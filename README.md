# archive_engine

Verified, encrypted archives of PostgreSQL rows for Rails applications.

The application says which rows belong together. The engine reads them from one
moment, writes one encrypted file, stores it, reads it back, and records a
receipt. It can prove an archive loads by restoring it into a schema of its own
and comparing every row.

The engine never deletes rows and never restores into the application's own
tables. Both stay in the application.

## What the engine does

- Reads every table of a scope from the same moment, in a transaction that
  cannot write, a bounded number of rows at a time.
- Writes one gzip-compressed, AES-256-GCM encrypted file per archive. Every
  archive has its own data key, stored on the receipt encrypted with a master
  key.
- Records a manifest: rows, a digest and the columns of every table.
- Uploads through Active Storage, then downloads the object again and checks it
  against the receipt.
- Restores into an isolated schema, compares row by row, and drops the schema.
- Runs a scheduled job under limits an operator can change without a deploy:
  one worker at a time, a pause, a nightly budget of units and bytes, a stop
  after repeated failures, and a wait while a replica is behind.

## Requirements

Ruby 3.4 or later, Rails 8.1, PostgreSQL, and an Active Storage service. The
application must define `ApplicationRecord`: the engine's models inherit from
it and live in the application's database.

## Installation

```ruby
gem 'archive_engine', git: 'https://github.com/reallyenglish-global/archive_engine.git', tag: 'v0.3.0'
```

Copy the migration and run it:

```
bin/rails archive_engine:install:migrations
bin/rails db:migrate
```

Turtle already has both tables from its own migration and must not copy this one.

## Usage

Describe what to archive by subclassing `ArchiveEngine::Scope`:

```ruby
class CourseEventsScope < ArchiveEngine::Scope
  def initialize(course_id)
    super()
    @scope_id = course_id
  end

  def scope_type = 'course_events'
  def selections = { 'events' => "t.course_id = #{scope_id}" }

  def validate!(db)
    raise ArchiveEngine::Invalid, 'course not found' unless db.select_value("SELECT 1 FROM courses WHERE id = #{scope_id}")
  end
end
```

Predicates are SQL written by the application, never input from a request.
`scope.rb` documents the optional parts: excluded columns, a completeness check
over every table of the database, row weights, and files kept with the rows.

Archive, then prove the archive loads:

```ruby
keyring = ArchiveEngine::Keyring.from_env('ARCHIVE_KEY', old: 'ARCHIVE_OLD_KEYS')
store = ArchiveEngine::Store.new(service_name: 'archives', keyring: keyring, application: 'myapp')

receipt = store.archive(CourseEventsScope.new(42))
check = ArchiveEngine::IsolatedRestore.new(store).call(receipt)
check.outcome # => 'passed'
```

`ARCHIVE_KEY` holds 32 random bytes in base64. To change it, put the new key
first, list the old one in `ARCHIVE_OLD_KEYS`, and call `store.rewrap!(receipt)`
for every receipt. Archives are not rewritten.

A receipt whose `verified_at` is set says the rows can be restored. It is never
permission to delete on its own.

### A scheduled job

Subclass `ArchiveEngine::NightlyRun`. The engine keeps the limits; the
application says when the window is open and what to archive next:

```ruby
class CourseEventsRun < ArchiveEngine::NightlyRun
  def self.window?(now) = now.utc.hour >= 22
  def self.night(now) = now.utc.to_date

  def initialize(run:, store:)
    super(run: run)
    @store = store
  end

  private

  def log_name = 'course_events'

  def advanced?(deadline)
    id = Course.where('id > ?', @run.cursor_id).order(:id).pick(:id)
    return stop('complete') if id.nil?

    @store.archive(CourseEventsScope.new(id)) { |receipt| charge(receipt, cursor_id: id) }
    true
  end
end
```

For one receipt per step, pass `cursor_id:` to `charge` inside the archive block.
Verification, budget and cursor then commit together. Saving the cursor after
`archive` returns can repeat a completed step after an interruption. Omit the
keyword when the receipt does not finish the step.

An operator creates the run, which starts paused, and resumes it:

```ruby
run = ArchiveRun.create!(name: 'course_events_nightly', scope_type: 'course_events', units_per_night: 10_000)
run.resume!
```

A scheduler then calls it as often as it likes; each call continues from the
saved cursor:

```ruby
CourseEventsRun.new(run: run, store: store).call(deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15)
```

`ArchiveEngine::ReplicationGuard` makes the job wait while the database has no
replica or a replica is behind. Pass another `guard:` where that does not apply.

## Development

```
bundle install
bundle exec rspec
bundle exec rubocop
```

The specs run against a small Rails application in `spec/dummy` and need a
local PostgreSQL. They create the database `archive_engine_test` and rebuild
its schema on every run. Set `DATABASE_URL`, or `DATABASE_HOST` and
`DATABASE_NAME`, to use another server.

## Restore and test boundaries

- `ArchiveEngine::IsolatedRestore.new(store, statement_timeout_ms: 60_000)` sets a transaction-local PostgreSQL timeout per statement, not for the whole run. Use a positive integer up to 2,147,483,647 ms.
- Rows use PostgreSQL JSONB semantics. JSON whitespace, key order and duplicate keys are not preserved (last value wins). Store original text separately if byte fidelity matters.
- The immutable header records the original key fingerprint. After rewrapping, use the receipt for the current fingerprint.
- Specs rebuild the public schema. Use a disposable PostgreSQL database named `archive_engine_test` only.

## Streaming replication test

As a non-root user with PostgreSQL server tools (`initdb`, `pg_ctl` and
`pg_basebackup`) from the same installation on `PATH`, run:

```sh
bundle exec ruby script/test_streaming_replication.rb
```

This starts a disposable primary and standby on private Unix sockets.
It checks the guard before streaming, on the standby, during healthy
replication, with an inactive slot, after slot removal and after disconnect.
CI runs the same test, including a pause in WAL replay to verify that the
guard reports `replica_lag` and clears once the standby catches up.
It does not need an application database.

## License

MIT. See [LICENSE](LICENSE).
## Receipt persistence and interrupted writes

`Store` defaults to `ArchiveEngine::Persistence::Postgres`. A replacement passed via
`persistence:` must pass the atomic persistence examples. The receipt and the caller's
checkpoint must share a database transaction and connection. Source queries, restore
and worker coordination still require PostgreSQL. SQLite and MySQL are not yet certified.
Redis may supplement durable evidence, not replace it or join a SQL transaction.

Call `store.reconcile(receipt, stale_before: 1.hour.ago)` with a freshly loaded receipt.
This is read-only. Skip `:inactive` or `:in_progress`; check configuration for
`:wrong_service`. `:present` confirms presence only, not integrity. Investigate
`:missing` and storage exceptions separately; neither permits source deletion.
For `:uncommitted`, confirm the writer stopped and retry the normal archive operation
from the source. Never promote a leftover upload to verified evidence.

Reconciliation reads the persisted receipt without changing the caller. Retry storage errors with backoff. If a verified object is missing, suspend deletion and investigate; presence alone is not integrity proof.

Isolated verification materializes embedded files in temporary storage and checks
sizes and digests without uploading to live storage. Allow disk space for all files.
