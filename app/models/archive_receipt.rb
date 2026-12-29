# frozen_string_literal: true

# Receipt for one encrypted archive in object storage. It is created before the
# upload, so an interrupted upload can always be found. Only a verified receipt
# says that the rows can be restored. Never permission to delete on its own.
class ArchiveReceipt < ApplicationRecord
  has_many :archive_checks, dependent: :restrict_with_exception

  self.filter_attributes += [:wrapped_data_key]

  def verified?
    verified_at.present? && cancelled_at.nil? && erased_at.nil?
  end

  scope :of, ->(scope) { where(scope_type: scope.scope_type, scope_id: scope.scope_id) }
  # Covers rows that are still online. Archives of deleted rows are permanent
  # and are never replaced, so they are not "current".
  scope :current, -> { where(cancelled_at: nil, source_deleted_at: nil, erased_at: nil) }
  scope :verified, -> { current.where.not(verified_at: nil) }

  # The object is kept: cancelling only withdraws the receipt. The database
  # refuses this once the online rows were deleted.
  def cancel!
    update!(cancelled_at: Time.current)
  end
end
