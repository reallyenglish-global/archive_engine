# frozen_string_literal: true

require_relative 'lib/archive_engine/version'

Gem::Specification.new do |spec|
  spec.name = 'archive_engine'
  spec.version = ArchiveEngine::VERSION
  spec.authors = ['ReallyEnglish']
  spec.summary = 'Verified, encrypted archives of PostgreSQL rows for Rails applications.'
  spec.homepage = 'https://github.com/reallyenglish-global/archive_engine'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.4'
  spec.metadata['allowed_push_host'] = 'https://rubygems.pkg.github.com/reallyenglish-global'
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = Dir['app/**/*.rb', 'db/migrate/*.rb', 'lib/**/*.rb', 'README.md', 'CHANGELOG.md', 'LICENSE']
  spec.require_paths = ['lib']

  spec.add_dependency 'activerecord', '>= 8.1', '< 9'
  spec.add_dependency 'activestorage', '>= 8.1', '< 9'
  spec.add_dependency 'pg', '>= 1.5'
  spec.add_dependency 'railties', '>= 8.1', '< 9'
end
