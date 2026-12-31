# frozen_string_literal: true

module ArchiveEngine
  module Persistence
    # Keeps receipt transitions and the caller checkpoint in one database transaction.
    class Sql
      def fetch(id)
        ArchiveReceipt.uncached { ArchiveReceipt.find(id) }
      end

      def cancel_pending(scope)
        ArchiveReceipt.current.of(scope).where(verified_at: nil).find_each(&:cancel!)
      end

      def create(**attributes)
        ArchiveReceipt.create!(**attributes)
      end

      def commit(receipt, started)
        # An older receipt stays valid until its replacement is proven.
        ArchiveReceipt.transaction do
          # Another archive of the same rows may have withdrawn this one meanwhile.
          receipt.lock!
          raise Invalid, 'archive was already committed' if receipt.verified_at
          raise Invalid, 'archive was replaced while it was written' if receipt.cancelled_at || receipt.erased_at

          ArchiveReceipt.verified.where(scope_type: receipt.scope_type, scope_id: receipt.scope_id).find_each(&:cancel!)
          receipt.archive_checks.create!(kind: 'readback', outcome: 'passed', started_at: started, finished_at: Time.current)
          receipt.update!(verified_at: Time.current)
          yield receipt if block_given?
        end
      end
    end

    class Postgres < Sql; end
  end
end
