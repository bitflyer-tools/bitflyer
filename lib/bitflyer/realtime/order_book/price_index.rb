# frozen_string_literal: true

module Bitflyer
  module Realtime
    class OrderBook
      # Tracks the best key with a binary heap. Once depth is requested, also maintains a
      # sorted array of price keys for subsequent depth views.
      class PriceIndex
        def initialize(descending:, keys: [])
          @descending = descending
          rebuild(keys)
        end

        def rebuild(keys)
          @heap = keys.dup
          @positions = {}
          @ordered_keys = nil
          @heap.each_with_index { |key, index| @positions[key] = index }
          ((@heap.size / 2) - 1).downto(0) { |index| sift_down(index) }
        end

        def best
          @heap.first
        end

        def ordered_levels(side)
          keys = (@ordered_keys ||= sort_prices)
          side.fetch_values(*keys)
        end

        def invalidate_ordering
          @ordered_keys = nil
        end

        def add(key)
          return if @positions.key?(key)

          @ordered_keys&.then { |keys| keys.insert(ordered_position(keys, key), key) }
          @heap << key
          i = @heap.size - 1
          @positions[key] = i
          sift_up(i)
        end

        def remove(key)
          i = @positions.delete(key)
          return unless i

          @ordered_keys&.then { |keys| keys.delete_at(ordered_position(keys, key)) }
          moved = @heap.pop
          return unless moved
          return if i == @heap.size

          @heap[i] = moved
          @positions[moved] = i
          sift_down(i)
          sift_up(i)
        end

        private

        def sort_prices
          keys = @heap.sort
          keys.reverse! if @descending
          keys
        end

        def ordered_position(keys, key)
          keys.bsearch_index { |price| !before?(price, key) } || keys.length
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
