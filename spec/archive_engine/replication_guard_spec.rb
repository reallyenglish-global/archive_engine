# frozen_string_literal: true

RSpec.describe ArchiveEngine::ReplicationGuard do
  let(:healthy) do
    { 'standbys' => 1, 'unreadable' => 0, 'lag_seconds' => nil, 'behind_bytes' => 0, 'inactive_slots' => 0, 'retained_bytes' => 5 }
  end

  def reason(change = {})
    described_class.new(read: -> { healthy.merge(change) }).reason
  end

  it 'reads the real views, and waits when there is no replica' do
    expect(described_class.new.reason).to eq('no_replica')
  end

  it 'allows work when every client and slot keeps up' do
    expect(reason).to be_nil
    expect(reason('lag_seconds' => 10, 'behind_bytes' => 64.megabytes, 'retained_bytes' => 1.gigabyte)).to be_nil
  end

  it 'waits for anything that is behind, missing or unreadable' do
    expect(reason('standby' => true)).to eq('not_primary')
    expect(reason('standbys' => 0)).to eq('no_replica')
    expect(reason('unreadable' => 1)).to eq('replica_unreadable')
    expect(reason('lag_seconds' => 10.1)).to eq('replica_lag')
    expect(reason('behind_bytes' => 64.megabytes + 1)).to eq('replica_lag')
    expect(reason('inactive_slots' => 1)).to eq('slot_inactive')
    expect(reason('retained_bytes' => 1.gigabyte + 1)).to eq('wal_retained')
  end

  it 'waits when nothing can be read' do
    guard = described_class.new(read: -> { raise ActiveRecord::StatementInvalid })
    expect(guard.reason).to eq('replication_unreadable')
  end
end
