# frozen_string_literal: true

# Durable state of one scheduled archive job, created by an operator. The
# pause, budget and cursor are read before every scope and need no deploy.
class ArchiveRun < ApplicationRecord
  LEASE = 10.minutes
  # Taken while a lease is claimed, so two runs cannot both see the other idle.
  LEASE_LOCK = 1_531_001

  validates :name, presence: true
  validates :units_per_night, numericality: { only_integer: true, greater_than: 0 }
  validates :bytes_per_night, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true

  def pause!
    update!(paused: true)
  end

  def resume!
    update!(paused: false)
  end

  # One worker at a time across every run, so the replication guard watches a
  # single writer. A killed worker's lease expires.
  # @return [Boolean] whether the block ran
  def with_lease?
    token = LEASE.from_now.floor(6)
    return false unless claim(token)

    begin
      yield token
    ensure
      self.class.where(id: id, leased_until: token).update_all(leased_until: nil) # rubocop:disable Rails/SkipsModelValidations
    end
    true
  end

  def open_night!(date)
    return if night == date

    update!(night: date, night_units: 0, night_bytes: 0, night_failures: 0, stopped_reason: nil, unhealthy_since: nil)
  end

  def budget_spent?
    night_units >= units_per_night || (bytes_per_night.present? && night_bytes >= bytes_per_night)
  end

  private

  def lease_taken?
    case self.class.connection.adapter_name
    when 'PostgreSQL'
      self.class.connection.execute("SELECT pg_advisory_xact_lock(#{LEASE_LOCK})")
    when 'SQLite'
      # Obtain the writer lock before checking the global lease.
      self.class.connection.execute('UPDATE archive_runs SET leased_until = leased_until WHERE 0 = 1')
    when 'Mysql2'
      return self.class.order(:id).lock.pluck(:leased_until).compact.any? { |expiry| expiry >= Time.current }
    else
      raise NotImplementedError, 'Unsupported lease adapter'
    end
    self.class.exists?(leased_until: Time.current..)
  end

  def claim(token)
    self.class.transaction(requires_new: true) do
      next false if lease_taken?

      self.class.where(id: id).update_all(leased_until: token) == 1 # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
