# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::OrderBook::PriceIndex do
  subject(:index) { described_class.new(descending: descending) }

  def add_price(price)
    index.add(price.to_r)
  end

  def check_index(keys)
    heap = index.instance_variable_get(:@heap)
    expect(heap).to match_array(keys)
    expect(index.instance_variable_get(:@positions)).to eq(heap.each_with_index.to_h)
    expect(index.best).to eq(best_of(keys))
    levels = keys.to_h { |key| [key, key] }
    expect(index.ordered_levels(levels)).to eq(descending ? keys.sort.reverse : keys.sort)
  end

  shared_examples 'a price index' do
    it 'has no best key when empty' do
      expect(index.best).to be_nil
    end

    it 'does nothing when removing from an empty index' do
      expect { index.remove(10.to_r) }.not_to raise_error
      expect(index.best).to be_nil
    end

    it 'does nothing when removing a key that was never added' do
      add_price(10)
      index.remove(99.to_r)
      expect(index.best).to eq(10)
    end

    it 'ignores adding a key that is already tracked' do
      add_price(10)
      add_price(10)
      index.remove(10.to_r)
      expect(index.best).to be_nil
    end

    it 'removes the only key directly without needing to rebalance' do
      add_price(10)
      index.remove(10.to_r)
      expect(index.best).to be_nil
    end
  end

  shared_examples 'a price index with multiple keys' do
    it 'keeps the heap invariant while building and draining a deeper heap' do
      keys = [50, 10, 90, 30, 70, 20, 80, 40, 60, 100, 5, 95, 15, 85, 25]
      present = []

      keys.each do |key|
        add_price(key)
        present << key
        expect(index.best).to eq(best_of(present))
      end

      [60, 10, 80, 50, 100].each do |key|
        present.delete(key)
        index.remove(key.to_r)
        expect(index.best).to eq(best_of(present))
      end

      until present.empty?
        key = present.shift
        index.remove(key.to_r)
        expect(index.best).to eq(best_of(present))
      end
    end
  end

  shared_examples 'indexed heap repair' do
    include_examples 'indexed removals'

    it 'writes each new best price once and ignores duplicates with cached depth' do
      keys = (1..16).to_a
      keys.reverse! unless descending
      positions = index.instance_variable_get(:@positions)
      allow(positions).to receive(:[]=).and_call_original

      keys.each_with_index do |key, i|
        index.add(key)
        index.add(key)
        expect(positions).to have_received(:[]=).with(key, anything).once
        check_index(keys.take(i + 1))
      end
    end

    it 'moves the last key up when removing a worse key below the root' do
      keys = [1, 8, 2, 9, 10, 3, 4]
      keys.map! { |key| 11 - key } if descending
      index.rebuild(keys)
      check_index(keys)
      index.remove(keys[3])
      check_index(keys - [keys[3]])
      expect(index.instance_variable_get(:@positions).fetch(keys.last)).to eq(1)
    end
  end

  shared_examples 'indexed removals' do
    it 'writes the displaced key only at its final position after removing the root' do
      keys = (1..15).to_a
      keys.reverse! if descending
      index.rebuild(keys)
      positions = index.instance_variable_get(:@positions)
      allow(positions).to receive(:[]=).and_call_original

      index.remove(keys.first)

      expect(positions).to have_received(:[]=).with(keys.last, anything).once
    end

    it 'tracks positions through rebuilds, root and interior removals, and reinsertion' do
      keys = (1..15).to_a
      index.rebuild(keys.reverse)
      check_index(keys)
      root = index.best
      index.remove(root)
      check_index(keys - [root])
      interior = index.instance_variable_get(:@heap).fetch(1)
      index.remove(interior)
      check_index(keys - [root, interior])
      index.add(root)
      check_index(keys - [interior])
      index.rebuild([30, 10, 20])
      check_index([10, 20, 30])
    end
  end

  context 'when ascending (asks)' do
    let(:descending) { false }

    def best_of(present)
      present.min
    end

    include_examples 'a price index'
    include_examples 'a price index with multiple keys'
    include_examples 'indexed heap repair'

    it 'tracks the lowest key as keys are added in any order' do
      [30, 10, 20].each { |key| add_price(key) }
      expect(index.best).to eq(10)
    end

    it 'moves to the next lowest key after the best key is removed' do
      [30, 10, 20].each { |key| add_price(key) }
      index.remove(10.to_r)
      expect(index.best).to eq(20)
      index.remove(20.to_r)
      expect(index.best).to eq(30)
      index.remove(30.to_r)
      expect(index.best).to be_nil
    end

    it 'keeps the best key unchanged after removing a non-best key' do
      [30, 10, 20].each { |key| add_price(key) }
      index.remove(20.to_r)
      expect(index.best).to eq(10)
    end
  end

  context 'when descending (bids)' do
    let(:descending) { true }

    def best_of(present)
      present.max
    end

    include_examples 'a price index'
    include_examples 'a price index with multiple keys'
    include_examples 'indexed heap repair'

    it 'tracks the highest key as keys are added in any order' do
      [10, 30, 20].each { |key| add_price(key) }
      expect(index.best).to eq(30)
    end

    it 'moves to the next highest key after the best key is removed' do
      [10, 30, 20].each { |key| add_price(key) }
      index.remove(30.to_r)
      expect(index.best).to eq(20)
      index.remove(20.to_r)
      expect(index.best).to eq(10)
      index.remove(10.to_r)
      expect(index.best).to be_nil
    end

    it 'keeps the best key unchanged after removing a non-best key' do
      [10, 30, 20].each { |key| add_price(key) }
      index.remove(20.to_r)
      expect(index.best).to eq(30)
    end
  end
end
