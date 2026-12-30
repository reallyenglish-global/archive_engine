# frozen_string_literal: true

module ArchiveEngine
  # Says why bulk work must wait, or nil when it may continue. Looks at every
  # replication client and slot, because one that falls behind makes the primary
  # keep WAL. Anything that cannot be read counts as a reason to wait.
  class ReplicationGuard
    MAX_LAG_SECONDS = 10
    MAX_BEHIND_BYTES = 64.megabytes
    MAX_RETAINED_BYTES = 1.gigabyte

    # @param read [#call] returns the replication figures
    def initialize(read: nil)
      @read = read || method(:replication)
    end

    def reason
      state = @read.call
      return 'replication_unreadable' unless state.is_a?(Hash)
      return 'not_primary' if state['standby']
      return 'replication_unreadable' unless complete_metrics?(state)

      replica_reason(state)
    rescue ActiveRecord::StatementInvalid
      'replication_unreadable'
    end

    private

    def complete_metrics?(state)
      state.values_at('standbys', 'unreadable', 'inactive_slots').none?(&:nil?) &&
        state.key?('lag_seconds') && state.key?('retained_bytes')
    end

    def replica_reason(state)
      return 'no_replica' unless state['standbys'].to_i.positive?
      return 'replica_unreadable' if state['unreadable'].to_i.positive?
      return 'replication_unreadable' if state['behind_bytes'].nil?
      return 'replica_lag' if state['lag_seconds'].to_f > MAX_LAG_SECONDS || state['behind_bytes'].to_i > MAX_BEHIND_BYTES
      return 'slot_inactive' if state['inactive_slots'].to_i.positive?

      'wal_retained' if state['retained_bytes'].to_i > MAX_RETAINED_BYTES
    end

    # replay_lag is NULL on an idle connection, so the byte distance decides
    # whether a client can be read at all. A standby is a client that does not
    # use a logical slot: it may have no slot, so no slot reports its absence.
    def replication
      db = ApplicationRecord.connection
      return { 'standby' => true } if db.select_value('SELECT pg_is_in_recovery()')

      db.uncached { db.select_one(<<~SQL.squish) }
        SELECT clients.*, slots.* FROM (
          SELECT count(*) FILTER (WHERE NOT EXISTS (
                   SELECT 1 FROM pg_replication_slots s WHERE s.active_pid = pid AND s.slot_type = 'logical'
                 )) AS standbys,
                 count(*) FILTER (WHERE state IS DISTINCT FROM 'streaming' OR replay_lsn IS NULL) AS unreadable,
                 extract(epoch FROM max(replay_lag)) AS lag_seconds,
                 max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS behind_bytes
          FROM pg_stat_replication
        ) clients CROSS JOIN (
          SELECT count(*) FILTER (WHERE NOT active) AS inactive_slots,
                 max(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_bytes
          FROM pg_replication_slots
        ) slots
      SQL
    end
  end
end
