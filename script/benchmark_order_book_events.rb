# frozen_string_literal: true

# Run from the repository root with bundle exec ruby script/benchmark_order_book_events.rb.
require 'bigdecimal'
require 'bitflyer/realtime/websocket'

def measure(&)
  GC.start
  before = GC.stat(:total_allocated_objects)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  100.times(&)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  [elapsed * 1000, GC.stat(:total_allocated_objects) - before]
end

feeds = Bitflyer::Realtime::OrderBookFeeds.new
registry = Bitflyer::Realtime::SubscriptionRegistry.new { |_, _, start| start.call }
connection = Struct.new(:transport).new
subscriptions = Bitflyer::Realtime::SubscriptionSession.new(connection, registry, feeds, nil, nil)
book = subscriptions.order_book(product_code: 'BTC_JPY')
registry.lock.synchronize { registry.setup(feeds.channels, nil) { |error| raise error } }.join
2.times { |id| registry.acknowledge(id) { [nil] } }

bids = Array.new(1000) { |index| { price: index + 1, size: 0.125 } }
json = JSON.generate(['lightning_board_snapshot_BTC_JPY', { bids: bids, asks: [] }])
puts "Ruby #{RUBY_VERSION}, JSON #{JSON::VERSION}, median of 5 runs of 100 snapshots"
[nil, BigDecimal].each do |decimal_class|
  session = Bitflyer::Realtime::SocketIOSession.new(connection, nil, subscriptions, nil, [], nil, decimal_class:)
  10.times { session.emit_message(json:) }
  times, allocations = Array.new(5) { measure { session.emit_message(json:) } }.transpose
  abort 'Unexpected order book' unless book.current.bids.size == bids.size && book.current.best_bid.size.is_a?(Float)

  puts format('%<mode>s: %<ms>.2f ms, %<objects>d objects',
              mode: decimal_class || 'Default', ms: times.sort[2], objects: allocations.sort[2])
end
