# frozen_string_literal: true

# Run with ruby -Ilib script/benchmark_ohlcv.rb on each revision.
require 'benchmark'
require 'bitflyer/market_data'

def measure(executions)
  before = GC.stat(:total_allocated_objects)
  elapsed = Benchmark.realtime { Bitflyer::MarketData.ohlcv(executions, interval: 60) }
  [elapsed * 1000, GC.stat(:total_allocated_objects) - before]
end

count = 100_000
start = Time.utc(2026, 1, 1)
puts "Ruby #{RUBY_VERSION}, #{count} executions, medians of five warmed runs"
[10, count].each do |per_second|
  executions = Array.new(count) do |id|
    timestamp = (start + id.div(per_second)).iso8601
    { 'id' => id, 'exec_date' => timestamp, 'price' => id, 'size' => 0.01 }
  end

  measure(executions)
  times, allocations = Array.new(5) { measure(executions) }.transpose
  puts "#{per_second} executions/second: #{times.sort[2].round(1)} ms, #{allocations.sort[2]} allocations"
end
