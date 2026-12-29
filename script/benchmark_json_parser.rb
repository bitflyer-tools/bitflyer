# frozen_string_literal: true

# Run from the repository root with ruby -Ilib script/benchmark_json_parser.rb.
require 'benchmark'
require 'bitflyer/json_parser'

parser = Bitflyer.const_get(:JsonParser)
url = 'https://example.com'
suffix = 'a' * 900_000
records = Array.new(1000) do |id|
  { id:, nickname: 'alice', message: 'hello', date: '2026-01-01T00:00:00Z' }
end
records.last[:message] = url
iterations = 50

puts "Ruby #{RUBY_VERSION}, JSON #{JSON::VERSION}, #{iterations} parses per input"
{
  'Early URL' => [url, suffix],
  'No slashes' => [url.tr('/', 'x'), suffix],
  'Final record URL' => records
}.each do |label, input|
  json = JSON.generate(input)
  iterations.times { parser.parse(json) }
  before = GC.stat(:total_allocated_objects)
  elapsed = Benchmark.realtime { iterations.times { parser.parse(json) } }
  allocated = GC.stat(:total_allocated_objects) - before
  puts format('%<label>s: %<ms>.2f ms, %<allocated>d allocations', label:, ms: elapsed * 1000, allocated:)
end
