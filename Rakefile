# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rspec/core/rake_task'
require 'rubygems/installer'
require 'tmpdir'

PUBLIC_SIGNATURE_LIBRARIES = %w[uri net-http forwardable openssl timeout].freeze
PRIVATE_PRODUCT_CODE_TYPES = {
  child_orders: ['String?'],
  parent_orders: ['String?'],
  executions: ['String?'],
  each_execution: ['String?', 'String?'],
  positions: ['String?'],
  trading_commission: ['String?'],
  send_child_order: ['String'],
  cancel_child_order: %w[String String],
  cancel_parent_order: %w[String String],
  cancel_all_child_orders: ['String']
}.freeze

RSpec::Core::RakeTask.new(:spec)

task default: :spec

desc 'Type check lib/ against the RBS signatures in sig/'
task steep: :validate_public_signatures do
  sh 'steep check'
end

desc 'Validate the public RBS signatures from an installed gem'
task :validate_public_signatures do
  Dir.mktmpdir('bitflyer-signatures') do |directory|
    package = File.join(directory, 'bitflyer.gem')
    sh 'gem', 'build', 'bitflyer.gemspec', '--output', package
    installed = Gem::Installer.at(package, install_dir: directory, ignore_dependencies: true).install
    signatures = File.join(installed.full_gem_path, 'sig')
    libraries = PUBLIC_SIGNATURE_LIBRARIES.flat_map { |library| ['-r', library] }
    sh 'rbs', '-I', signatures, *libraries, 'validate'
    validate_websocket_subscription_signature(signatures)
    validate_private_product_code_signatures(signatures)
    validate_websocket_channel_snapshot_signatures(signatures)
    validate_realtime_channel_constant_signatures(signatures)
    validate_order_book_side_signatures(signatures)
    validate_private_constants_are_hidden(signatures)
  end
end

def validate_private_product_code_signatures(signatures)
  loader = RBS::EnvironmentLoader.new(core_root: nil)
  loader.add(path: Pathname(signatures))
  environment = RBS::Environment.from_loader(loader)
  client = RBS::TypeName.parse('::Bitflyer::HTTP::Private::Client')
  methods = environment.class_decls.fetch(client).primary_decl.members
                       .grep(RBS::AST::Members::MethodDefinition)
                       .to_h { |method| [method.name, method.overloads] }

  PRIVATE_PRODUCT_CODE_TYPES.each do |method, expected|
    types = methods.fetch(method).map do |overload|
      overload.method_type.type.optional_keywords.fetch(:product_code).type.to_s
    end
    abort "Unexpected product_code signature for Private::Client##{method}: #{types.inspect}" unless types == expected
  end
end

def validate_private_constants_are_hidden(signatures)
  loader = RBS::EnvironmentLoader.new(core_root: nil)
  loader.add(path: Pathname(signatures))
  environment = RBS::Environment.from_loader(loader)

  %w[
    ::Bitflyer::HTTP::REQUEST_TIMEOUT
    ::Bitflyer::HTTP::IdPagination
    ::Bitflyer::HTTP::Private::ParentOrderValidator
    ::Bitflyer::HTTP::Private::ParentOrderValidator::PARENT_ORDER_CONDITION_COUNTS
    ::Bitflyer::HTTP::Private::ParentOrderValidator::PARENT_ORDER_REQUIRED_FIELDS
    ::Bitflyer::HTTP::Private::ParentOrderValidator::PARENT_ORDER_CONDITION_FIELDS
    ::Bitflyer::HTTP::Private::RequestNumberValidator
    ::Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE
  ].each do |constant|
    name = RBS::TypeName.parse(constant)
    if environment.constant_decls.key?(name) || environment.class_decls.key?(name)
      abort "Unexpected private constant in public signatures: #{constant}"
    end
  end
end

def validate_websocket_channel_snapshot_signatures(signatures)
  loader = RBS::EnvironmentLoader.new
  PUBLIC_SIGNATURE_LIBRARIES.each { |library| loader.add(library: library) }
  loader.add(path: Pathname(signatures))
  builder = RBS::DefinitionBuilder.new(env: RBS::Environment.from_loader(loader).resolve_type_names)
  client = builder.build_instance(RBS::TypeName.parse('::Bitflyer::Realtime::WebSocketClient'))

  {
    channel_names: %i[each map include? [] empty? length size],
    channel_callbacks: %i[each each_pair map [] fetch key? keys values empty? length size]
  }.each do |reader, expected|
    type = client.methods.fetch(reader).method_types.fetch(0).type.return_type
    abort "Expected WebSocketClient##{reader} to return a read-only interface" unless type.is_a?(RBS::Types::Interface)

    methods = builder.build_interface(type.name).methods.keys
    unless methods.sort == expected.sort
      abort "Unexpected methods on WebSocketClient##{reader}: #{methods.sort.inspect}"
    end
  end
end

def validate_realtime_channel_constant_signatures(signatures)
  loader = RBS::EnvironmentLoader.new
  PUBLIC_SIGNATURE_LIBRARIES.each { |library| loader.add(library: library) }
  loader.add(path: Pathname(signatures))
  environment = RBS::Environment.from_loader(loader).resolve_type_names
  builder = RBS::DefinitionBuilder.new(env: environment)

  %w[PUBLIC_EVENT_NAMES MARKETS PUBLIC_CHANNEL_NAMES PRIVATE_CHANNEL_NAMES CHANNEL_NAMES].each do |constant|
    name = RBS::TypeName.parse("::Bitflyer::Realtime::#{constant}")
    type = environment.constant_decls.fetch(name).decl.type
    abort "Expected #{name} to use a read-only interface" unless type.is_a?(RBS::Types::Interface)

    methods = builder.build_interface(type.name).methods.keys
    expected = %i[each map include? [] fetch first last empty? length size]
    abort "Unexpected methods on #{name}: #{methods.sort.inspect}" unless methods.sort == expected.sort
  end
end

def validate_order_book_side_signatures(signatures)
  loader = RBS::EnvironmentLoader.new
  PUBLIC_SIGNATURE_LIBRARIES.each { |library| loader.add(library: library) }
  loader.add(path: Pathname(signatures))
  builder = RBS::DefinitionBuilder.new(env: RBS::Environment.from_loader(loader).resolve_type_names)
  order_book = '::Bitflyer::Realtime::OrderBook'
  view = builder.build_instance(RBS::TypeName.parse("#{order_book}::View"))

  %i[bids asks].each do |reader|
    type = view.methods.fetch(reader).method_types.fetch(0).type.return_type
    abort "Expected OrderBook::View##{reader} to return a read-only interface" unless type.is_a?(RBS::Types::Interface)

    methods = builder.build_interface(type.name).methods.keys
    expected = %i[each map [] fetch first last empty? length size]
    unless methods.sort == expected.sort
      abort "Unexpected methods on OrderBook::View##{reader}: #{methods.sort.inspect}"
    end
  end
end

def validate_websocket_subscription_signature(signatures)
  require 'rbs'

  loader = RBS::EnvironmentLoader.new(core_root: nil)
  loader.add(path: Pathname(signatures))
  environment = RBS::Environment.from_loader(loader)
  {
    'Client' => 'String | Symbol channel_name',
    'WebSocketClient' => 'channel_name: Symbol'
  }.each do |client, parameter|
    name = RBS::TypeName.parse("::Bitflyer::Realtime::#{client}")
    subscriptions = environment.class_decls.fetch(name).primary_decl.members
                               .grep(RBS::AST::Members::MethodDefinition)
                               .select { |method| method.kind == :instance && method.name == :subscribe }
    expected = RBS::Parser.parse_method_type("(#{parameter}) ?{ (untyped message) -> void } -> void")
    next if subscriptions.flat_map(&:overloads).map(&:method_type) == [expected]

    abort "Expected #{client}#subscribe to accept (#{parameter}) and an optional message block"
  end
end
