# frozen_string_literal: true

require 'rails/engine'

module ArchiveEngine
  # Adds app/ of this gem to the application's autoload paths. The models use
  # the application's own ApplicationRecord and therefore its database.
  class Engine < ::Rails::Engine
    engine_name 'archive_engine'
  end
end
