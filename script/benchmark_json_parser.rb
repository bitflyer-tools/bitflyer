# frozen_string_literal: true

# Run from the repository root with ruby -Ilib script/benchmark_json_parser.rb.
require 'benchmark'
require 'bitflyer/json_parser'

parser = Bitflyer.const_get(:JsonParser)
url = 'https://example.com'
suffix = 'a' * 900_000
iterations = 5

puts "Ruby #{RUBY_VERSION}, JSON #{JSON::VERSION}, #{iterations} parses per input"
{ 'Early URL' => url, 'No slashes' => url.tr('/', 'x') }.each do |label, prefix|
  json = JSON.generate([prefix, suffix])
  iterations.times { parser.parse(json) }
  elapsed = Benchmark.realtime { iterations.times { parser.parse(json) } }
  puts format('%<label>s: %<ms>.2f ms', label:, ms: elapsed * 1000)
end
