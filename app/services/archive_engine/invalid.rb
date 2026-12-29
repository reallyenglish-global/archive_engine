# frozen_string_literal: true

module ArchiveEngine
  # The archive, its receipt or its scope cannot be trusted. Messages never
  # contain row data.
  class Invalid < StandardError; end
end
