# frozen_string_literal: true

RSpec.describe ArchiveEngine::NightlyRun do
  include ActiveSupport::Testing::TimeHelpers

  before { travel_to Time.utc(2027, 1, 10, 23, 0) }

  after { travel_back } # rubocop:disable Rails/RedundantTravelBack -- these are not Rails example groups

  let(:store) do
    ArchiveEngine::Store.new(service_name: 'test', keyring: ArchiveEngine::Keyring.new([SecureRandom.random_bytes(32)]), application: 'dummy')
  end
  let(:guard) { instance_double(ArchiveEngine::ReplicationGuard, reason: nil) }
  let(:run) { ArchiveRun.create!(name: 'course_events_nightly', scope_type: 'course_events', units_per_night: 100, paused: false) }
  let(:nightly) { CourseEventsRun.new(run: run, store: store, guard: guard) }
  let(:far) { Process.clock_gettime(Process::CLOCK_MONOTONIC) + 600 }
  let(:service) { ActiveStorage::Blob.services.fetch('test') }
  let!(:courses) do
    Array.new(3) { Course.create!(learner_id: 1).tap { |course| Event.create!(course_id: course.id, kind: 'attempt') } }
  end

  def archived = ArchiveReceipt.verified.order(:scope_id).pluck(:scope_id)

  it 'archives every scope, charges the budget and releases the lease' do
    expect(nightly.call(deadline: far)).to be(true)
    expect(archived).to eq(courses.map(&:id))
    expect(run.reload).to have_attributes(night: Date.new(2027, 1, 10), night_units: 3, stopped_reason: 'complete',
                                          cursor_moved_at: Time.current, leased_until: nil)
    expect(run.night_bytes).to eq(ArchiveReceipt.sum(:byte_size))
  end

  def resume_and_check_receipts
    CourseEventsRun.new(run: ArchiveRun.find(run.id), store: store, guard: guard).call(deadline: far)
    expect(archived).to eq(courses.map(&:id))
    expect(run.reload).to have_attributes(night_units: 3, night_bytes: ArchiveReceipt.verified.sum(:byte_size),
                                          cursor_id: courses.last.id, stopped_reason: 'complete', leased_until: nil)
  end

  it 'resumes without repeating a scope interrupted just after commit' do
    allow(store).to receive(:archive).and_wrap_original do |original, scope, &charge|
      original.call(scope, &charge)
      raise Interrupt
    end
    expect { nightly.call(deadline: far) }.to raise_error(Interrupt)
    expect(archived).to eq([courses.first.id])
    expect(run.reload.cursor_id).to eq(courses.first.id)
    allow(store).to receive(:archive).and_call_original
    resume_and_check_receipts
  end

  it 'replaces an unverified receipt after interruption following upload' do
    allow(store).to receive(:upload).and_wrap_original do |original, *args|
      original.call(*args)
      raise Interrupt
    end
    expect { nightly.call(deadline: far) }.to raise_error(Interrupt)
    abandoned = ArchiveReceipt.current.sole
    expect(abandoned).not_to be_verified
    expect(run.reload).to have_attributes(cursor_id: 0, night_units: 0, night_bytes: 0)
    allow(store).to receive(:upload).and_call_original
    resume_and_check_receipts
    expect(ArchiveReceipt.current.exists?(abandoned.id)).to be(false)
  end

  it 'rolls back the cursor and budget when interrupted inside verification' do
    allow(nightly).to receive(:charge).and_wrap_original do |original, receipt, **options|
      original.call(receipt, **options)
      raise Interrupt
    end
    expect { nightly.call(deadline: far) }.to raise_error(Interrupt)
    expect(archived).to be_empty
    expect(run.reload).to have_attributes(cursor_id: 0, night_units: 0, night_bytes: 0)
    resume_and_check_receipts
  end

  it 'stops at the budget and continues the next night' do
    run.update!(units_per_night: 2)
    2.times { nightly.call(deadline: far) }
    expect(archived).to eq(courses.first(2).map(&:id))
    expect(run.reload.stopped_reason).to eq('budget')

    travel 1.day
    nightly.call(deadline: far)
    expect(archived).to eq(courses.map(&:id))
  end

  it 'stops at a byte budget' do
    run.update!(bytes_per_night: 1)
    nightly.call(deadline: far)
    expect(archived).to eq([courses.first.id])
    expect(run.reload.stopped_reason).to eq('budget')
  end

  it 'obeys a pause made while it runs, and a new run starts paused' do
    allow(store).to receive(:archive).and_wrap_original do |original, scope, &charge|
      original.call(scope, &charge).tap { ArchiveRun.find(run.id).pause! }
    end
    nightly.call(deadline: far)
    expect(archived).to eq([courses.first.id])
    expect(ArchiveRun.create!(name: 'new', scope_type: 'learner', units_per_night: 1)).to be_paused
  end

  it 'does nothing outside its window or after its deadline' do
    travel_to Time.utc(2027, 1, 10, 12)
    nightly.call(deadline: far)
    expect(run.reload.night).to be_nil

    travel_to Time.utc(2027, 1, 10, 23)
    nightly.call(deadline: 0)
    expect(ArchiveReceipt.count).to eq(0)
    expect(run.reload).to have_attributes(night: Date.new(2027, 1, 10), stopped_reason: nil, leased_until: nil)
  end

  it 'waits while a replica lags, stops for the night after five minutes, and tries again tomorrow' do
    allow(guard).to receive(:reason).and_return('replica_lag')
    nightly.call(deadline: far)
    expect(run.reload).to have_attributes(stopped_reason: nil, unhealthy_since: Time.current)

    travel 6.minutes
    nightly.call(deadline: far)
    expect(run.reload.stopped_reason).to eq('replica_lag')

    allow(guard).to receive(:reason).and_return(nil)
    nightly.call(deadline: far)
    expect(archived).to be_empty
    travel 1.day
    nightly.call(deadline: far)
    expect(archived).to eq(courses.map(&:id))
    expect(run.reload.unhealthy_since).to be_nil
  end

  it 'persists the stop together with the third failure even if interrupted' do
    allow(service).to receive(:upload).and_raise(ActiveStorage::IntegrityError)
    allow(nightly).to receive(:save_checkpoint).and_wrap_original do |original, **attrs|
      result = original.call(**attrs)
      raise Interrupt if attrs[:night_failures] == 3

      result
    end

    expect { nightly.call(deadline: far) }.to raise_error(Interrupt)
    expect(run.reload.stopped_reason).to eq('failures')
  end

  it 'honors an interrupted failure limit until the next night' do
    run.update!(night: CourseEventsRun.night(Time.current), night_failures: 3)
    nightly.call(deadline: far)
    expect(archived).to be_empty
    expect(run.reload.stopped_reason).to eq('failures')

    travel 1.day
    nightly.call(deadline: far)
    expect(archived).not_to be_empty
    expect(run.reload.night_failures).to eq(0)
  end

  it 'counts failures, logs only the error class, and stops after three' do
    allow(service).to receive(:upload).and_raise(ActiveStorage::IntegrityError, 'learner@example.test')
    allow(Rails.logger).to receive(:error)
    nightly.call(deadline: far)
    expect(run.reload).to have_attributes(night_failures: 3, stopped_reason: 'failures', night_units: 0)
    expect(archived).to be_empty
    expect(Rails.logger).to have_received(:error).with("course_events.failed scope_id=#{courses.first.id} error=ActiveStorage::IntegrityError")
  end

  it 'lets one run work at a time' do
    other = ArchiveRun.create!(name: 'other', scope_type: 'learner', units_per_night: 1, leased_until: 5.minutes.from_now)
    expect(nightly.call(deadline: far)).to be(false)
    expect(archived).to be_empty
    other.update!(leased_until: 1.minute.ago)
    expect(nightly.call(deadline: far)).to be(true)
  end

  it 'does not verify or charge after another worker claims the lease during upload' do
    replacement = 20.minutes.from_now
    allow(service).to receive(:upload).and_wrap_original do |original, *args, **options|
      original.call(*args, **options).tap { ArchiveRun.find(run.id).update!(leased_until: replacement, night_units: 7, cursor_id: 42) }
    end
    expect(nightly.call(deadline: far)).to be(false)
    expect(archived).to be_empty
    expect(run.reload).to have_attributes(leased_until: replacement, night_units: 7, cursor_id: 42, night_failures: 0)
  end
end
