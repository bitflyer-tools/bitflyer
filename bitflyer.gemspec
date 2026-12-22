# frozen_string_literal: true

lib = File.expand_path('lib', __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'bitflyer/version'

Gem::Specification.new do |spec|
  spec.name          = 'bitflyer'
  spec.version       = Bitflyer::VERSION
  spec.required_ruby_version = '>= 3.3'
  spec.authors       = ['Yuji Ueki']
  spec.email         = ['unhappychoice@gmail.com']
  spec.summary       = 'Bitflyer API wrapper'
  spec.description   = 'Fetch market data, manage orders, and subscribe to realtime events through the bitFlyer API.'
  spec.homepage      = 'https://github.com/bitflyer-tools/bitflyer'
  spec.license       = 'MIT'
  package_paths      = %w[
    lib/**/*.rb exe/bitflyer-console exe/bitflyer-export exe/bitflyer-record-executions
    sig{,-private}/**/*.rbs docs/**/* *.md LICENSE.txt bitflyer.gemspec
    .github/images/public-markets.png
  ]
  package_files = Dir.glob(package_paths, base: __dir__) - ['sig-private/websocket-driver.rbs']
  spec.files         = package_files.select { |path| File.file?(File.join(__dir__, path)) }.sort
  spec.bindir        = 'exe'
  spec.executables   = %w[bitflyer-console bitflyer-export bitflyer-record-executions]
  spec.require_paths = ['lib']

  spec.add_dependency 'csv', '>= 3.0.9'
  spec.add_dependency 'irb', '>= 1.12.0'
  # BoundedResponseLineReads uses Net::BufferedIO's buffer offset and size helper.
  spec.add_dependency 'net-protocol', '>= 0.2.0'
  spec.add_dependency 'websocket-driver', '~> 0.9', '>= 0.9.2'
  spec.add_development_dependency 'bundler', '~> 4.0'
  spec.add_development_dependency 'pry'
  spec.add_development_dependency 'rake'
  spec.add_development_dependency 'rspec'
  spec.add_development_dependency 'rubocop'
end
