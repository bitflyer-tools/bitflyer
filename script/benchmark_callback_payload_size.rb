# frozen_string_literal: true

# Run from the repository root with bundle exec ruby script/benchmark_callback_payload_size.rb.
require_relative '../lib/bitflyer/realtime/callback_payload_size'

sizer = Bitflyer::Realtime.const_get(:CallbackPayloadSize)
budget = 8 * 1024 * 1024
executions = Array.new(500) do |index|
  {
    'id' => 1_000_000 + index,
    'side' => index.even? ? 'BUY' : 'SELL',
    'price' => 15_000_000 + index,
    'size' => (index + 1) / 10_000.0,
    'exec_date' => '2026-01-01T00:00:00.123456Z',
    'buy_child_order_acceptance_id' => 'JRF20260101-000000-000001',
    'sell_child_order_acceptance_id' => 'JRF20260101-000000-000002'
  }
end

puts "Ruby #{RUBY_VERSION}, JSON #{JSON::VERSION}"
[
  ['500 executions', executions, 500],
  ['400,000 newlines', "\n" * 400_000, 3]
].each do |label, payload, iterations|
  expected = JSON.generate(payload, allow_nan: true).bytesize
  abort 'Unexpected payload size' unless sizer.measure(payload, budget) == expected
  abort 'Accepted an over-budget payload' unless sizer.measure(payload, expected - 1).nil?

  [iterations, 50].min.times { sizer.measure(payload, budget) }
  GC.start
  before = GC.stat(:total_allocated_objects)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  iterations.times { sizer.measure(payload, budget) }
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  allocated = GC.stat(:total_allocated_objects) - before

  puts "#{label}, #{expected} JSON bytes, #{iterations} iterations"
  puts format('%<elapsed>.3f seconds, %<allocated>d allocated objects', elapsed: elapsed, allocated: allocated)
end
