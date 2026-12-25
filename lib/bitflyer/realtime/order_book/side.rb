# frozen_string_literal: true

require_relative 'price_index'

module Bitflyer
  module Realtime
    class OrderBook
      class Side
        def initialize(levels, descending:)
          @levels = snapshot_levels(levels)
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
          entries = level_updates(levels)
          entries.keep_if { |_, entry| entry.fetch('size').positive? }
          check_depth(entries.size)
          entries.transform_values { |entry| build_level(entry) }
        end

        def merge_level(entry)
          key = validated_price_key(entry)
          return 0 unless key

          existing = @levels[key]
          return 0 unless changed?(existing, entry)

          if entry.fetch('size').positive?
            unless existing
              check_depth(@levels.size + 1)
              @index.add(key)
            end
            @levels[key] = build_level(entry)
          else
            @levels.delete(key)
            @index.remove(key)
          end
          1
        end

        def merge_levels(levels)
          updates = level_updates(levels)
          # @type var additions: Array[price_key]
          additions = []
          # @type var removals: Array[price_key]
          removals = []
          keep_upserts!(updates, additions, removals)

          depth = @levels.size
          check_depth(depth + additions.size - removals.size)
          removals.each { |key| @levels.delete(key) }
          updates.each { |key, entry| @levels[key] = build_level(entry) }
          update_index(additions, removals, depth) unless additions.empty? && removals.empty?
          updates.size + removals.size
        end

        def keep_upserts!(updates, additions, removals)
          updates.keep_if do |key, entry|
            existing = @levels[key]
            next false unless changed?(existing, entry)

            if entry.fetch('size').positive?
              additions << key unless existing
              true
            else
              removals << key
              false
            end
          end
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

        def changed?(existing, entry)
          return entry.fetch('size').positive? unless existing

          !existing.price.eql?(entry.fetch('price')) || !existing.size.eql?(entry.fetch('size'))
        end

        def check_depth(depth)
          return if depth <= MAX_LEVELS_PER_SIDE

          raise ArgumentError, "Order book side exceeds #{MAX_LEVELS_PER_SIDE} levels"
        end

        def level_updates(levels)
          # @type var updates: Hash[price_key, level_entry]
          updates = {}
          levels.each do |entry|
            key = validated_price_key(entry)
            updates[key] = entry if key
          end
          updates
        end

        def price_key(price)
          return price if price.is_a?(Integer)

          integer = price.to_i
          price == integer ? integer : price
        end

        def validated_price_key(entry)
          price = entry.fetch('price')
          size = entry.fetch('size')
          unless valid_level_number?(price) && valid_level_number?(size)
            raise ArgumentError, 'Order book price and size must be finite non-negative numbers ' \
                                 "(integers limited to #{MAX_LEVEL_INTEGER_BITS} bits)"
          end

          price_key(price) unless price.zero?
        end

        def build_level(entry)
          Level.new(price: entry.fetch('price'), size: entry.fetch('size'))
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
