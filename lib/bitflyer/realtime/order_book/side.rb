# frozen_string_literal: true

require_relative 'price_index'

module Bitflyer
  module Realtime
    class OrderBook
      class Side
        def initialize(levels, descending:)
          @levels = snapshot_levels(levels)
          check_depth(@levels.size)
          @index = PriceIndex.new(descending: descending, keys: @levels.keys)
          @ordered_levels = nil
        end

        def best
          key = @index.best
          key && @levels.fetch(key)
        end

        def ordered_levels
          @ordered_levels ||= @index.ordered_levels(@levels).freeze
        end

        def update(levels)
          return 0 if levels.empty?

          changes = levels.size == 1 ? merge_level(levels.fetch(0)) : merge_levels(levels)
          @ordered_levels = nil if changes.positive?
          changes
        end

        private

        def snapshot_levels(levels)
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
          side
        end

        def merge_level(entry)
          level = parse_level(entry)
          return 0 unless level

          key = price_key(level.price)
          return 0 unless changed?(key, level)

          if level.size.positive?
            unless @levels.key?(key)
              check_depth(@levels.size + 1)
              @index.add(key)
            end
            @levels[key] = level
          else
            @levels.delete(key)
            @index.remove(key)
          end
          1
        end

        def merge_levels(levels)
          updates = level_updates(levels)
          updates.keep_if { |key, level| changed?(key, level) }
          return 0 if updates.empty?

          upserts, removals = updates.keys.partition { |key| updates.fetch(key).size.positive? }
          additions = upserts.reject { |key| @levels.key?(key) }
          depth = @levels.size
          check_depth(depth + additions.size - removals.size)

          removals.each { |key| @levels.delete(key) }
          upserts.each { |key| @levels[key] = updates.fetch(key) }
          update_index(additions, removals, depth)
          updates.size
        end

        def update_index(additions, removals, previous_depth)
          changes = additions.size + removals.size
          if changes >= BULK_PRICE_CHANGE_THRESHOLD
            return @index.rebuild(@levels.keys) if changes * 2 >= previous_depth

            @index.invalidate_ordering
          end

          removals.each { |key| @index.remove(key) }
          additions.each { |key| @index.add(key) }
        end

        def changed?(key, level)
          existing = @levels[key]
          return level.size.positive? unless existing

          !existing.price.eql?(level.price) || !existing.size.eql?(level.size)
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

        def valid_level_number?(value)
          case value
          when Integer then value >= 0 && value.bit_length <= MAX_LEVEL_INTEGER_BITS
          when Float then value.finite? && value >= 0
          else false
          end
        end
      end
      private_constant :Side
    end
  end
end
