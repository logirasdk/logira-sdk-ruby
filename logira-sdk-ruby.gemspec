Gem::Specification.new do |s|
  s.name        = 'logira-sdk-ruby'
  s.version     = '0.1.0'
  s.summary     = 'Official Ruby client library for Logira'
  s.description = 'Official Ruby client library for the Logira structured logging API. Buffers and batches log entries with automatic flushing and graceful shutdown.'
  s.authors     = ['Logira']
  s.email       = 'support@logirasdk.com'
  s.homepage    = 'https://logirasdk.com'
  s.license     = 'MIT'
  s.metadata    = {
    'homepage_uri'    => 'https://logirasdk.com',
    'source_code_uri' => 'https://github.com/logirasdk/logira-sdk-ruby',
    'changelog_uri'   => 'https://github.com/logirasdk/logira-sdk-ruby/blob/main/CHANGELOG.md',
    'rubygems_mfa_required' => 'true'
  }
  s.required_ruby_version = '>= 2.7'
  s.files       = Dir['lib/**/*.rb']
  s.require_paths = ['lib']

  s.add_development_dependency 'rspec', '~> 3.12'
end
