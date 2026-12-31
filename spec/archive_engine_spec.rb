# frozen_string_literal: true

RSpec.describe ArchiveEngine do
  before { Snapshot.create!(course_id: course.id, events: Array.new(3) { |i| { id: i, kind: 'attempt' } }) }

  after { FileUtils.remove_entry(directory) }

  let(:directory) { Dir.mktmpdir }
  let(:key) { SecureRandom.random_bytes(32) }
  let(:store) { ArchiveEngine::Store.new(service_name: 'test', keyring: ArchiveEngine::Keyring.new([key]), application: 'dummy') }

  let!(:owner) { Learner.create!(name: 'Synthetic Learner', email: 'learner@example.test') }
  let!(:course) { Course.create!(learner_id: owner.id) }
  let!(:events) do
    [Event.create!(course_id: course.id, kind: 'attempt',
                   detail: { 'text' => "tab\tline\nquote' \\ 日本語 é", 'number' => 1.234567890123456789e-8 }),
     Event.create!(course_id: course.id, kind: 'study-time', duration: 45)]
  end
  let(:scope) { CourseEventsScope.new(course.id) }
  let(:learner) { LearnerScope.new(owner.id) }

  def path = File.join(directory, 'one.archive')
  def service = ActiveStorage::Blob.services.fetch('test')
  def invalid = ArchiveEngine::Invalid

  def text(table, where = 'true')
    ApplicationRecord.connection.select_values("SELECT to_jsonb(t)::text FROM #{table} t WHERE #{where} ORDER BY id")
  end

  describe ArchiveEngine::ArchiveFile do
    let(:file) { described_class.new(path: path, data_key: key) }

    it 'normalizes duplicate JSON keys using PostgreSQL JSONB semantics' do
      Event.connection.execute(%q(UPDATE events SET raw_detail = '{"k":1,"k":2}'))
      file.write(scope)
      file.read do |_manifest, rows, blobs|
        row = rows.to_a.first.last
        expect(JSON.parse(row).fetch('raw_detail')).to eq('k' => 2)
        expect(row.scan('"k"').size).to eq(1)
        blobs.to_a
      end
    end

    it 'keeps every selected row exactly as PostgreSQL prints it and nothing else' do
      Event.create!(course_id: Course.create!(learner_id: owner.id).id, kind: 'attempt')
      manifest = file.write(scope)

      expect(manifest).to include(format: 'archive-2', scope_type: 'course_events', scope_id: course.id,
                                  subject_user_id: owner.id, byte_size: File.size(path))
      expect(manifest[:tables].transform_values { |t| t.values_at(:rows, :units) })
        .to eq(events: [2, 2], snapshots: [1, 3])
      file.read do |_manifest, rows, blobs|
        expect(rows.to_a).to eq(text('events', "course_id = #{course.id}").map { |row| ['events', row] } +
                                text('snapshots').map { |row| ['snapshots', row] })
        expect(blobs.to_a).to be_empty
      end
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(File.binread(path)).not_to include('study-time')
    end

    it 'leaves out excluded columns and carries files, read after the snapshot has ended' do
      learner.files = { 'avatar-1' => "\x00\xFFbinary bytes".b, 'empty' => '' }
      manifest = file.write(learner)

      expect(manifest[:tables][:learners][:columns]).not_to include('email')
      expect(manifest[:excluded_columns]).to eq(learners: ['email'])
      file.read do |_manifest, rows, blobs|
        expect(rows.to_a.map(&:first).tally).to eq('learners' => 1, 'courses' => 1)
        expect(rows.to_a.to_s).not_to include(owner.email)
        expect(blobs.to_a.map(&:last).join).to eq("\x00\xFFbinary bytes".b)
      end
    end

    it 'is refused when a byte was changed, a wrong key is used, or the header was edited' do
      file.write(scope)
      original = File.binread(path)
      expect { described_class.new(path: path, data_key: SecureRandom.random_bytes(32)).read { nil } }.to raise_error(invalid, /damaged/)

      [original.sub('course_events', 'course_eventz'), original.dup.tap { |data| data.setbyte(-40, data.getbyte(-40) ^ 1) },
       original[0...-1], 'ARCHIVE-2'].each do |damaged|
        File.binwrite(path, damaged)
        expect { file.read { nil } }.to raise_error(invalid)
      end
    end

    it 'refuses to overwrite, to exceed its size limit, or to run inside a transaction, and leaves no partial file' do
      expect { file.write(scope, max_bytes: 100) }.to raise_error(invalid, /byte limit/)
      expect { ApplicationRecord.transaction { file.write(scope) } }.to raise_error(invalid, /another transaction/)
      expect { file.write(CourseEventsScope.new(0)) }.to raise_error(invalid, /course not found/)
      expect(File.exist?(path)).to be(false)
      file.write(scope)
      expect { file.write(scope) }.to raise_error(Errno::EEXIST)
    end

    it 'refuses rows that changed since they were previewed' do
      preview = ArchiveEngine::Selection.new(scope).preview
      expect(file.write(scope, expected_selection: preview[:selection_sha256])).to include(selection_sha256: preview[:selection_sha256])
      events.last.update!(duration: 46)
      other = described_class.new(path: "#{path}.2", data_key: key)
      expect { other.write(scope, expected_selection: preview[:selection_sha256]) }.to raise_error(invalid, /changed since/)
    end

    it 'refuses a complete scope while a table is neither selected nor excluded' do
      learner.complete = true
      expect { file.write(learner) }.to raise_error(invalid, /neither selected nor excluded: .*\bevents\b/)
      learner.excluded = ApplicationRecord.connection.tables - %w[learners courses]
      expect(file.write(learner)[:excluded_tables]).to include('events')
    end
  end

  describe ArchiveEngine::Store do
    it 'rejects unusable digests before downloading the archive' do
      receipt = store.archive(scope)
      allow(service).to receive(:download).and_call_original
      [nil, 'g' * 64, 'a' * 63].each do |digest|
        receipt.sha256 = digest
        expect { store.with_archive(receipt) { raise 'unexpected yield' } }.to raise_error(invalid, /differs/)
      end
      expect(service).not_to have_received(:download)
    end

    it 'fails receipt size validation even if the digest matches' do
      receipt = store.archive(scope)
      receipt.byte_size += 1
      check = ArchiveEngine::IsolatedRestore.new(store).call(receipt)
      expect(check.outcome).to eq('failed')
    end

    it 'stops at the first chunk exceeding the receipt size' do
      receipt = store.archive(scope)
      allow(service).to receive(:download) do |_, &consume|
        consume.call('x' * receipt.byte_size)
        consume.call('x')
        raise 'download continued past the limit'
      end
      expect { store.with_archive(receipt) { raise 'unexpected yield' } }.to raise_error(invalid, /differs/)
    end

    it 'gives every archive its own key, so one can be erased and the master key replaced' do
      first = store.archive(scope)
      second = store.archive(learner)
      expect(first.wrapped_data_key).not_to eq(second.wrapped_data_key)
      expect(service.download(first.object_key).lines[1]).to include('"application":"dummy"')
      expect(first.attributes.to_s).not_to include(key.unpack1('H*'))
      expect(first.inspect).not_to include('wrapped_data_key: "')

      new_key = SecureRandom.random_bytes(32)
      new_store = described_class.new(service_name: 'test', keyring: ArchiveEngine::Keyring.new([new_key, key]), application: 'dummy')
      object = service.download(first.object_key)
      new_store.rewrap!(first)
      expect(service.download(first.object_key)).to eq(object)
      only_new = described_class.new(service_name: 'test', keyring: ArchiveEngine::Keyring.new([new_key]), application: 'dummy')
      only_new.with_archive(first) { |archive| archive.read { |manifest| expect(manifest[:scope_id]).to eq(course.id) } }
      expect { store.with_archive(first) { nil } }.to raise_error(invalid, /unknown key/)
      expect { only_new.with_archive(second) { nil } }.to raise_error(invalid, /unknown key/)

      store.erase!(second)
      expect(second.reload).to have_attributes(wrapped_data_key: nil, erased_at: be_present)
      expect(service.exist?(second.object_key)).to be(false)
      expect { store.with_archive(second) { nil } }.to raise_error(invalid, /erased/)
      expect(ArchiveReceipt.where(subject_user_id: owner.id).count).to eq(2)
    end

    it 'does not open a key that was moved to another receipt' do
      first = store.archive(scope)
      second = store.archive(learner)
      second.update!(wrapped_data_key: first.wrapped_data_key)
      expect { store.with_archive(second) { nil } }.to raise_error(invalid, /cannot be opened/)
    end

    it 'keeps the receipt of deleted rows when the same scope is archived again' do
      full = store.archive(scope)
      expect(full).to have_attributes(rows_count: 3, units_count: 5, uploaded_at: be_present, verified_at: be_present)
      expect(store.archive(scope)).to be_verified
      expect(full.reload.cancelled_at).to be_present

      kept = ArchiveReceipt.verified.sole
      kept.update!(source_deleted_at: Time.current)
      Event.where(id: events.first.id).delete_all
      later = store.archive(scope)
      expect(kept.reload).to have_attributes(cancelled_at: nil, rows_count: 3)
      expect(later).to have_attributes(rows_count: 2, cancelled_at: nil)
      expect { kept.cancel! }.to raise_error(ActiveRecord::StatementInvalid, /archive_receipt_deleted_not_cancelled/)
      expect { ArchiveCheck.last.update!(outcome: 'failed') }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end

    it 'keeps one verified receipt when two archives of the same rows overlap' do
      other = nil
      overlapped = false
      allow(service).to receive(:upload).and_wrap_original do |original, *args, **options|
        original.call(*args, **options)
        next if overlapped

        overlapped = true
        other = store.archive(scope)
      end
      expect { store.archive(scope) }.to raise_error(invalid, /replaced while it was written/)
      expect(ArchiveReceipt.verified.sole).to eq(other)
      expect(ArchiveReceipt.where.not(id: other.id).sole).to have_attributes(verified_at: nil, cancelled_at: be_present)
    end

    it 'dates the archive no later than the moment its rows were read' do
      read_at = nil
      allow(scope).to receive(:validate!) { read_at = Time.now.utc }
      expect(store.archive(scope).snapshot_at).to be <= read_at
    end
  end

  describe ArchiveEngine::IsolatedRestore do
    let(:restore) { described_class.new(store) }

    it 'records failure when a restored attachment disappears during verification' do
      learner.files = { 'photo' => 'abc' }
      saved = store.archive(learner)
      allow(Digest::SHA256).to receive(:file).and_call_original
      allow(Digest::SHA256).to receive(:file).with(/archive-blobs/).and_raise(Errno::ENOENT)

      expect(restore.call(saved).outcome).to eq('failed')
    end

    it 'rejects unexpected files in the isolated attachment directory' do
      learner.files = { 'photo' => 'abc' }
      saved = store.archive(learner)
      allow(Dir).to receive(:mktmpdir).and_call_original
      allow(Dir).to receive(:mktmpdir).with('archive-blobs').and_wrap_original do |original, *args, **options, &block|
        original.call(*args, **options) do |dir|
          File.binwrite(File.join(dir, 'extra'), 'extra') if args.first == 'archive-blobs'
          block.call(dir)
        end
      end

      expect(restore.call(saved).outcome).to eq('failed')
    end

    it 'rejects corrupt restored attachment bytes' do
      learner.files = { 'photo' => 'abc' }
      saved = store.archive(learner)
      allow(Digest::SHA256).to receive(:file).and_call_original
      allow(Digest::SHA256).to receive(:file).with(/archive-blobs/).and_return(Digest::SHA256.new.update('bad'))
      expect(restore.call(saved).outcome).to eq('failed')
    end

    it 'restores binary and empty files in isolation' do
      learner.files = { 'photo' => "\x00\xFF".b, 'empty' => '' }
      expect(restore.call(store.archive(learner)).outcome).to eq('passed')
    end

    it 'rejects invalid statement timeouts' do
      [0, -1, 2_147_483_648, '20'].each do |value|
        expect { described_class.new(store, statement_timeout_ms: value) }.to raise_error(ArgumentError)
      end
    end

    it 'rejects a truncated wrapped key and records the failed restore' do
      receipt = store.archive(scope)
      receipt.update!(wrapped_data_key: 'x')
      expect(restore.call(receipt)).to have_attributes(outcome: 'failed', tables: nil, error_class: 'ArchiveEngine::Invalid')
    end

    it 'records a statement timeout and rolls back' do
      receipt = store.archive(scope)
      allow(ArchiveEngine::StagedRows).to receive(:fill) { |db, _| db.execute('SELECT pg_sleep(1)') }
      check = described_class.new(store, statement_timeout_ms: 20).call(receipt)
      expect(check).to have_attributes(outcome: 'failed', tables: nil, error_class: 'ActiveRecord::QueryCanceled')
    end

    it 'loads both kinds of scope into a schema of its own, compares every row and leaves nothing behind' do
      before = [text('events'), text('snapshots'), text('learners')]
      [store.archive(scope), store.archive(learner)].each do |receipt|
        check = restore.call(receipt)
        expect(check).to have_attributes(kind: 'isolated_restore', outcome: 'passed', target: "archive_restore_#{receipt.id}", error_class: nil)
        expect(check.tables.values).to all(include('different' => 0))
        expect(check.tables.transform_values { |t| t['restored'] }).to eq(receipt.tables.transform_values { |t| t['rows'] })
      end
      expect([text('events'), text('snapshots'), text('learners')]).to eq(before)
      expect(ApplicationRecord.connection.select_values("SELECT nspname FROM pg_namespace WHERE nspname LIKE 'archive_restore%'")).to be_empty
    end

    it 'fails when a restored row would differ, and records only the class of an error' do
      receipt = store.archive(scope)
      allow(ApplicationRecord.connection).to receive(:exec_update).and_wrap_original do |original, sql, *rest|
        original.call(sql.sub('WHERE a.source', "WHERE a.data->>'kind' <> 'study-time' AND a.source"), *rest)
      end
      expect(restore.call(receipt)).to have_attributes(outcome: 'failed', tables: include('events' => { 'expected' => 2, 'restored' => 1, 'different' => 2 }))

      allow(service).to receive(:download).and_raise(ActiveStorage::FileNotFoundError)
      expect(restore.call(receipt)).to have_attributes(outcome: 'failed', tables: nil, error_class: 'ActiveStorage::FileNotFoundError')
      expect(receipt.reload.verified_at).to be_present
    end

    it 'keeps learner data out of the text of its queries' do
      receipt = store.archive(scope)
      queries = []
      subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') { |event| queries << event.payload[:sql] }
      expect(restore.call(receipt)).to have_attributes(outcome: 'passed')
      expect(queries.join).to include('archived_rows')
      expect(queries.join).not_to match(/study-time|日本語/)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end
  end

  shared_examples 'atomic persistence' do
    it 'never replays a committed checkpoint' do
      receipt = store.archive(scope)
      adapter = ArchiveEngine::Persistence::Postgres.new
      expect { adapter.commit(receipt, Time.current) { raise 'duplicate' } }.to raise_error(invalid)
      expect(receipt.reload.verified?).to be(true)
    end

    it 'checks current receipt state without modifying stale callers' do
      receipt = store.archive(scope)
      ArchiveReceipt.find(receipt.id).cancel!
      allow(service).to receive(:exist?).and_call_original
      2.times { expect(store.reconcile(receipt, stale_before: Time.current)).to eq(:inactive) }
      expect(service).not_to have_received(:exist?)
      expect(receipt.cancelled_at).to be_nil
    end

    it 'ignores a missing object if cancelled during the storage check' do
      receipt = store.archive(scope)
      allow(service).to receive(:exist?) do
        ArchiveReceipt.find(receipt.id).cancel!
        false
      end

      expect(store.reconcile(receipt, stale_before: Time.current)).to eq(:inactive)
    end

    it 'does not mistake a storage outage for a missing archive' do
      receipt = store.archive(scope)
      allow(service).to receive(:exist?).and_raise(IOError)
      expect { store.reconcile(receipt, stale_before: Time.current) }.to raise_error(IOError)
    end

    it 'excludes competing lease owners and releases after an exception' do
      first = ArchiveRun.create!(name: 'first', scope_type: 'Course', units_per_night: 10, paused: false)
      second = ArchiveRun.create!(name: 'second', scope_type: 'Course', units_per_night: 10, paused: false)
      expect do
        first.with_lease? do
          expect(second.with_lease? { raise 'entered' }).to be(false)
          raise 'crash'
        end
      end.to raise_error('crash')
      expect(second.with_lease? { expect(second.reload.leased_until).not_to be_nil }).to be(true)
    end

    it 'rolls back verification on checkpoint failure and allows a fresh attempt' do
      previous = store.archive(scope)
      expect { store.archive(scope) { raise 'crash' } }.to raise_error('crash')
      expect(previous.reload.cancelled_at).to be_nil
      pending = ArchiveReceipt.order(:id).last
      expect(pending.verified_at).to be_nil
      expect(store.reconcile(pending, stale_before: 1.minute.from_now)).to eq(:uncommitted)
      expect(store.archive(scope).verified_at).not_to be_nil
      expect(pending.reload.cancelled_at).not_to be_nil
    end

    it 'reports missing objects without modifying verified evidence' do
      receipt = store.archive(scope)
      service.delete(receipt.object_key)
      expect(store.reconcile(receipt, stale_before: Time.current)).to eq(:missing)
      expect(receipt.reload.verified_at).not_to be_nil
    end
  end

  it_behaves_like 'atomic persistence'
end
