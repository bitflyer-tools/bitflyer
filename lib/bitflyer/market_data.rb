# frozen_string_literal: true

require 'time'

module Bitflyer
  module MarketData
    def self.ohlcv(executions, interval:)
      raise ArgumentError, 'interval must be a positive integer' unless interval.is_a?(Integer) && interval.positive?

      # @type var buckets: Hash[Integer, Bucket]
      buckets = {}
      executions.each do |execution|
        # @type var order: Bucket::order
        timestamp = execution.fetch('exec_date').strip
        time = Time.iso8601(timestamp.match?(/(?:Z|[+-]\d{2}(?::?\d{2})?)\z/i) ? timestamp : "#{timestamp}Z")
        start = time.to_i.div(interval) * interval
        price = execution.fetch('price')
        size = Rational(execution.fetch('size').to_s)
        order = [time, execution.fetch('id')]

        bucket = buckets[start]
        bucket ? bucket.add(order, price, size) : buckets[start] = Bucket.new(order, price, size)
      end
      buckets.keys.sort.map { |start| buckets.fetch(start).candle(Time.at(start).utc) }
    end

    class Bucket
      def initialize(order, price, size)
        @first = @last = order
        @open = @high = @low = @close = price
        @volume = size
      end

      def add(order, price, size)
        if (order <=> @first).to_i.negative?
          @first = order
          @open = price
        end
        if (order <=> @last).to_i.positive?
          @last = order
          @close = price
        end
        @high = price if price > @high
        @low = price if price < @low
        @volume += size
      end

      def candle(start)
        { start: start, open: @open, high: @high, low: @low, close: @close, volume: @volume.to_f }
      end
    end
    private_constant :Bucket
  end
end
