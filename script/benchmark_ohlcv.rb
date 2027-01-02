# frozen_string_literal: true

# Run with ruby -Ilib script/benchmark_ohlcv.rb on each revision.
require 'benchmark'
require 'bitflyer/market_data'

def measure(executions)
  before = GC.stat(:total_allocated_objects)
  elapsed = Benchmark.realtime { Bitflyer::MarketData.ohlcv(executions, interval: 60) }
  [elapsed * 1000, GC.stat(:total_allocated_objects) - before]
end

def report(label, executions)
  measure(executions)
  times, allocations = Array.new(5) { measure(executions) }.transpose
  puts "#{executions.size} executions, #{label}: #{times.sort[2].round(1)} ms, #{allocations.sort[2]} allocations"
end

count = 100_000
start = Time.utc(2026, 1, 1)
puts "Ruby #{RUBY_VERSION}, medians of five warmed runs"
[10, count].each do |per_second|
  executions = Array.new(count) do |id|
    timestamp = (start + id.div(per_second)).iso8601
    { 'id' => id, 'exec_date' => timestamp, 'price' => id, 'size' => 0.01 }
  end

  report("#{per_second} executions/second", executions)
end

start = Time.utc(2026, 12, 3)
distinct = Array.new(50_000) do |id|
  timestamp = (start + Rational(id, 100)).iso8601(3)
  { 'id' => id, 'exec_date' => timestamp, 'price' => 100 + id, 'size' => 1 }
end
report('distinct UTC milliseconds', distinct)

alternating = Array.new(count) do |id|
  size = id.even? ? '0.01' : '0.02'
  { 'id' => id, 'exec_date' => '2026-01-01T00:00:00Z', 'price' => 123, 'size' => size.dup }
end
report('alternating decimal sizes', alternating)
