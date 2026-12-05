# frozen_string_literal: true

module Bitflyer
  module Realtime
    class OrderBook
      # Tracks the best key with a binary heap. Once depth is requested, also maintains a
      # sorted array of levels for subsequent depth views.
      class PriceIndex
        def initialize(descending:, keys: [])
          @descending = descending
          @heap = keys.dup
          @positions = {}
          @ordered_levels = nil
          @heap.each_with_index { |key, index| @positions[key] = index }
          ((@heap.size / 2) - 1).downto(0) { |index| sift_down(index) }
        end

        def best
          @heap.first
        end

        def ordered_levels(side)
          (@ordered_levels ||= sort_prices(side)).dup
        end

        def invalidate_ordering
          @ordered_levels = nil
        end

        def update_level(key, level)
          @ordered_levels&.then { |levels| levels[ordered_position(levels, key)] = level }
        end

        def add(key, level)
          return if @positions.key?(key)

          @ordered_levels&.then { |levels| levels.insert(ordered_position(levels, key), level) }
          @heap << key
          i = @heap.size - 1
          @positions[key] = i
          sift_up(i)
        end

        def remove(key)
          i = @positions.delete(key)
          return unless i

          @ordered_levels&.then { |levels| levels.delete_at(ordered_position(levels, key)) }
          moved = @heap.pop
          return unless moved
          return if i == @heap.size

          @heap[i] = moved
          @positions[moved] = i
          sift_down(i)
          sift_up(i)
        end

        private

        def sort_prices(side)
          keys = @heap.sort
          keys.reverse! if @descending
          side.fetch_values(*keys)
        end

        def ordered_position(levels, key)
          levels.bsearch_index { |level| !before?(level.price.to_r, key) } || levels.length
        end

        def before?(lhs, rhs)
          @descending ? lhs > rhs : lhs < rhs
        end

        def swap(pos_a, pos_b)
          val_a = @heap.fetch(pos_a)
          val_b = @heap.fetch(pos_b)
          @heap[pos_a] = val_b
          @heap[pos_b] = val_a
          @positions[val_b] = pos_a
          @positions[val_a] = pos_b
        end

        def sift_up(idx)
          while idx.positive?
            parent = (idx - 1) / 2
            break unless before?(@heap.fetch(idx), @heap.fetch(parent))

            swap(idx, parent)
            idx = parent
          end
        end

        def sift_down(idx)
          size = @heap.size
          loop do
            left = (2 * idx) + 1
            right = (2 * idx) + 2
            top = idx
            top = left if left < size && before?(@heap.fetch(left), @heap.fetch(top))
            top = right if right < size && before?(@heap.fetch(right), @heap.fetch(top))
            break if top == idx

            swap(idx, top)
            idx = top
          end
        end
      end
    end
  end
end
