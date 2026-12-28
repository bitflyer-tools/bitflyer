# frozen_string_literal: true

# Run with ruby -Ilib script/benchmark_price_index.rb on each revision.
require 'benchmark'
require 'bitflyer/realtime/order_book/price_index'

class CountingPositions < Hash
  attr_reader :writes

  def []=(key, position)
    @writes = (@writes || 0) + 1
    super
  end
end

def new_index
  Bitflyer::Realtime::OrderBook::PriceIndex.new(descending: true)
end

def count_writes(prices)
  index = new_index
  positions = CountingPositions.new
  index.instance_variable_set(:@positions, positions)
  prices.each do |price|
    index.add(price)
    raise 'Incorrect best price' unless index.best == price
  end
  raise 'Incorrect positions' unless positions == index.instance_variable_get(:@heap).each_with_index.to_h

  positions.writes
end

def measure(prices)
  Benchmark.realtime do
    20.times do
      index = new_index
      prices.each { |price| index.add(price) }
    end
  end
end

prices = 1..5000
puts "Ruby #{RUBY_VERSION}, #{prices.size} successive best prices: #{count_writes(prices)} position writes"
measure(prices)
puts "20 builds, median of five warmed runs: #{Array.new(5) { measure(prices) }.sort[2].round(4)} s"
