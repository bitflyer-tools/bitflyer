# frozen_string_literal: true

require_relative 'order_book/price_index'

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
          next unless @state == :ready

          @current ||= View.new(
            bids: (@sorted_bids ||= @bid_index.ordered_levels(@bids).freeze),
            asks: (@sorted_asks ||= @ask_index.ordered_levels(@asks).freeze)
          )
        end
      end

      def top_of_book
        @lock.synchronize do
          next unless @state == :ready

          @top_of_book ||= TopOfBook.new(best_bid: @best_bid, best_ask: @best_ask)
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
          bid_levels = snapshot_side(bids)
          ask_levels = snapshot_side(asks)
          bid_index = PriceIndex.new(descending: true, keys: bid_levels.keys)
          ask_index = PriceIndex.new(descending: false, keys: ask_levels.keys)

          @bids = bid_levels
          @asks = ask_levels
          @bid_index = bid_index
          @ask_index = ask_index
          refresh_best_levels
          @state = staged ? :staged : :ready
        end
      end

      # @api private
      def update(message)
        @lock.synchronize do
          merge(message) unless @state == :empty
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
        @bids = {}
        @asks = {}
        @bid_index = PriceIndex.new(descending: true)
        @ask_index = PriceIndex.new(descending: false)
        @best_bid = nil
        @best_ask = nil
        @sorted_bids = nil
        @sorted_asks = nil
        @current = nil
        @top_of_book = nil
        @state = :empty
      end

      def merge(message)
        bids, asks = message_sides(message)
        @sorted_bids = @current = nil if merge_side(@bids, bids, @bid_index)
        @sorted_asks = @current = nil if merge_side(@asks, asks, @ask_index)
        refresh_best_levels
      end

      def message_sides(message)
        bids = message.fetch('bids')
        asks = message.fetch('asks')
        raise ArgumentError, 'Order book sides must be arrays' unless bids.is_a?(Array) && asks.is_a?(Array)

        [bids, asks]
      end

      def snapshot_side(levels)
        # @type var side: Hash[price_key, Level]
        side = {}
        levels.each do |entry|
          level = parse_level(entry)
          next unless level

          key = price_key(level.price)
          if level.size.positive?
            side[key] = level
          else
            side.delete(key)
          end
        end
        check_depth(side.size)
        side
      end

      def refresh_best_levels
        best_bid = best_level(@bids, @bid_index)
        best_ask = best_level(@asks, @ask_index)
        @top_of_book = nil unless @best_bid.equal?(best_bid) && @best_ask.equal?(best_ask)
        @best_bid = best_bid
        @best_ask = best_ask
      end

      def merge_side(side, levels, index)
        return false if levels.empty?
        return !merge_level(side, levels.fetch(0), index).nil? if levels.size == 1

        merge_levels(side, levels, index)
      end

      def merge_levels(side, levels, index)
        updates = level_updates(levels)
        upserts, removals = updates.keys.partition { |key| updates.fetch(key).size.positive? }
        changes = price_change_count(side, upserts, removals)
        bulk = changes >= BULK_PRICE_CHANGE_THRESHOLD
        rebuild = bulk && changes * 2 >= side.size
        index.invalidate_ordering if bulk && !rebuild

        changed = apply_updates(side, updates, upserts, removals, rebuild ? nil : index)
        index.rebuild(side.keys) if rebuild
        changed
      end

      def apply_updates(side, updates, upserts, removals, index)
        removed = removals.reduce(false) { |changed, key| !remove_level(side, index, key).nil? || changed }
        upserts.reduce(removed) { |changed, key| !set_level(side, index, key, updates.fetch(key)).nil? || changed }
      end

      def merge_level(side, entry, index)
        level = parse_level(entry)
        return unless level

        key = price_key(level.price)
        return remove_level(side, index, key) unless level.size.positive?

        check_depth(side.size + 1) unless side.key?(key)
        set_level(side, index, key, level)
      end

      def best_level(side, index)
        key = index.best
        key && side[key]
      end

      def price_change_count(side, upserts, removals)
        added = upserts.count { |key| !side.key?(key) }
        removed = removals.count { |key| side.key?(key) }
        check_depth(side.size + added - removed)
        added + removed
      end

      def check_depth(depth)
        return if depth <= MAX_LEVELS_PER_SIDE

        raise ArgumentError, "Order book side exceeds #{MAX_LEVELS_PER_SIDE} levels"
      end

      def level_updates(levels)
        # @type var updates: Hash[price_key, Level]
        updates = {}
        levels.each do |entry|
          level = parse_level(entry)
          updates[price_key(level.price)] = level if level
        end
        updates
      end

      def price_key(price)
        return price if price.is_a?(Integer)

        integer = price.to_i
        price == integer ? integer : price
      end

      def parse_level(entry)
        price = entry.fetch('price')
        size = entry.fetch('size')
        unless valid_level_number?(price) && valid_level_number?(size)
          raise ArgumentError, 'Order book price and size must be finite non-negative numbers ' \
                               "(integers limited to #{MAX_LEVEL_INTEGER_BITS} bits)"
        end

        Level.new(price: price, size: size) unless price.zero?
      end

      def set_level(side, index, key, level)
        existing = side[key]
        return if existing && existing.price.eql?(level.price) && existing.size.eql?(level.size)

        index&.add(key) unless existing
        side[key] = level
      end

      def remove_level(side, index, key)
        removed = side.delete(key)
        index&.remove(key) if removed
        removed
      end

      def valid_level_number?(value)
        case value
        when Integer then value >= 0 && value.bit_length <= MAX_LEVEL_INTEGER_BITS
        when Float then value.finite? && value >= 0
        else false
        end
      end
    end
  end
end
