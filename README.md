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

## Requirements

Ruby 3.4 or later, Rails 8.1, PostgreSQL, and an Active Storage service. The
application must define `ApplicationRecord`: the engine's models inherit from
it and live in the application's database.

## Installation

```ruby
gem 'archive_engine', git: 'https://github.com/reallyenglish-global/archive_engine.git', tag: 'v0.1.0'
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
