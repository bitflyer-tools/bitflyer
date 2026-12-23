# frozen_string_literal: true

require_relative 'order_book/side'

module Bitflyer
  module Realtime
    class OrderBook
      # Caps retained levels per side so a feed sending small deltas at distinct prices, or a single
      # oversized snapshot, cannot grow client memory without bound.
      MAX_LEVELS_PER_SIDE = 5_000
      MAX_LEVEL_INTEGER_BITS = 64
      BULK_PRICE_CHANGE_THRESHOLD = 64
      private_constant :MAX_LEVELS_PER_SIDE, :MAX_LEVEL_INTEGER_BITS, :BULK_PRICE_CHANGE_THRESHOLD

      class Level
        attr_reader :price, :size

        def initialize(price:, size:)
          @price = price
          @size = size
          freeze
        end
      end

      class TopOfBook
        attr_reader :best_bid, :best_ask

        def initialize(best_bid:, best_ask:)
          @best_bid = best_bid
          @best_ask = best_ask
          freeze
        end

        def spread
          bid = best_bid
          ask = best_ask
          return unless bid && ask

          # @type var ask_price: untyped
          ask_price = ask.price
          bid_price = bid.price
          if (ask_price.is_a?(Integer) && bid_price.is_a?(Float)) ||
             (ask_price.is_a?(Float) && bid_price.is_a?(Integer))
            return (ask_price.to_r - bid_price.to_r).to_f
          end

          ask_price - bid_price
        end
      end

      class View < TopOfBook
        attr_reader :bids, :asks

        def initialize(bids:, asks:)
          @bids = bids.freeze
          @asks = asks.freeze
          super(best_bid: bids.first, best_ask: asks.first)
        end
      end

      # The read-only object returned to callers. It exposes no way to replace, update, or
      # invalidate the book it wraps; only the realtime client's internal update path can do that.
      class Handle
        def initialize(order_book)
          @order_book = order_book
        end

        def current
          @order_book.current
        end

        def top_of_book
          @order_book.top_of_book
        end

        def ready?
          @order_book.ready?
        end
      end

      def initialize
        @lock = Mutex.new
        invalidate
      end

      def current
        @lock.synchronize do
          bids = @bids
          asks = @asks
          next unless @state == :ready && bids && asks

          @current ||= View.new(bids: bids.ordered_levels, asks: asks.ordered_levels)
        end
      end

      def top_of_book
        @lock.synchronize do
          bids = @bids
          asks = @asks
          next unless @state == :ready && bids && asks

          @top_of_book ||= TopOfBook.new(best_bid: bids.best, best_ask: asks.best)
        end
      end

      def ready?
        @lock.synchronize { @state == :ready }
      end

      # @api private
      def replace(message, staged: false)
        @lock.synchronize do
          reset
          bids, asks = message_sides(message)
          bid_side = Side.new(bids, descending: true)
          ask_side = Side.new(asks, descending: false)
          @bids = bid_side
          @asks = ask_side
          @state = staged ? :staged : :ready
        end
      end

      # @api private
      def update(message)
        @lock.synchronize do
          merge(message)
        rescue StandardError
          reset
          raise
        end
      end

      # @api private
      def publish_snapshot
        @lock.synchronize { @state = :ready if @state == :staged }
      end

      # @api private
      def invalidate
        @lock.synchronize { reset }
      end

      private

      def reset
        @bids = nil
        @asks = nil
        @current = nil
        @top_of_book = nil
        @state = :empty
      end

      def merge(message)
        bid_side = @bids
        ask_side = @asks
        return unless bid_side && ask_side

        bids, asks = message_sides(message)
        changes = bid_side.update(bids) + ask_side.update(asks)
        return if changes.zero?

        @current = nil
        top = @top_of_book
        @top_of_book = nil if top && !(top.best_bid.equal?(bid_side.best) && top.best_ask.equal?(ask_side.best))
      end

      def message_sides(message)
        bids = message.fetch('bids')
        asks = message.fetch('asks')
        raise ArgumentError, 'Order book sides must be arrays' unless bids.is_a?(Array) && asks.is_a?(Array)

        [bids, asks]
      end
    end
  end
end
