# frozen_string_literal: true

module ArchiveEngine
  # A scheduled archive job that does a bounded amount of work per night under
  # an ArchiveRun. One worker at a time. The lease, pause, window, deadline,
  # budget and replication are checked again before every scope.
  #
  # A subclass defines:
  #   self.window?(now)    whether work may run at this time
  #   self.night(now)      the date whose budget this time belongs to
  #   log_name             the prefix of its log lines
  #   advanced?(deadline)  archive some scopes and move the cursor; false ends
  #                        the call. It asks continue? before each scope, passes
  #                        each receipt to charge and each error to failed.
  class NightlyRun
    class LeaseLost < StandardError; end

    MAX_FAILURES = 3
    UNHEALTHY_LIMIT = 5.minutes

    def initialize(run:, guard: ReplicationGuard.new)
      @run = run
      @guard = guard
    end

    # @param deadline [Float] monotonic time after which no scope is started
    # @return [Boolean] whether this worker held the lease
    def call(deadline:)
      @run.with_lease? do |token|
        @token = token
        checkpoint { @run.open_night!(self.class.night(Time.current)) } if self.class.window?(Time.current)
        nil while continue?(deadline) && advanced?(deadline)
      end
    rescue LeaseLost
      false
    end

    private

    def check_lease!
      raise LeaseLost unless @run.leased_until == @token && @token > Time.current
    end

    def checkpoint
      @run.with_lock do
        check_lease!
        yield
      end
    end

    def save_checkpoint(**attributes)
      attributes[:cursor_moved_at] = Time.current if attributes.key?(:cursor_id) && attributes[:cursor_id] != @run.cursor_id
      checkpoint { @run.update!(attributes) }
    end

    def continue?(deadline)
      @run.reload
      check_lease!
      return false if @run.paused? || @run.stopped_reason || !self.class.window?(Time.current)
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      return stop('failures') if @run.night_failures >= MAX_FAILURES
      return stop('budget') if @run.budget_spent?

      healthy?
    end

    def healthy?
      reason = @guard.reason
      if reason.nil?
        save_checkpoint(unhealthy_since: nil) if @run.unhealthy_since
        return true
      end

      Rails.logger.warn("#{log_name}.waiting reason=#{reason}")
      save_checkpoint(unhealthy_since: Time.current) unless @run.unhealthy_since
      stop(reason) if @run.unhealthy_since <= UNHEALTHY_LIMIT.ago
      false
    end

    def stop(reason, **attributes)
      save_checkpoint(**attributes, stopped_reason: reason)
      Rails.logger.info("#{log_name}.stopped #{@run.attributes.slice('night', 'night_units', 'night_bytes', 'night_failures', 'stopped_reason').to_json}")
      nil
    end

    # Call inside the block of Store#archive: it joins the receipt's final
    # transaction, so an archive is verified and paid for together or not at all.
    # Pass the cursor when this receipt completes the step.
    def charge(receipt, cursor_id: nil)
      attributes = { night_units: @run.night_units + receipt.units_count, night_bytes: @run.night_bytes + receipt.byte_size }
      attributes[:cursor_id] = cursor_id unless cursor_id.nil?
      save_checkpoint(**attributes)
    end

    # The class only: a database message can contain learner data.
    def failed(error, scope_id)
      Rails.logger.error("#{log_name}.failed scope_id=#{scope_id} error=#{error.class}")
      failures = @run.night_failures + 1
      return stop('failures', night_failures: failures) if failures >= MAX_FAILURES

      save_checkpoint(night_failures: failures)
      nil
    end
  end
end
