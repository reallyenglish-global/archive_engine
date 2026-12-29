# frozen_string_literal: true

# One attempt to prove that an archive can be read. Append-only: a failed
# attempt stays beside a later pass.
class ArchiveCheck < ApplicationRecord
  belongs_to :archive_receipt

  def readonly?
    persisted?
  end
end
