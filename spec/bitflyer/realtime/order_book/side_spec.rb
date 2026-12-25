# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::OrderBook.const_get(:Side) do
  let(:side) { described_class.new(levels(1..3), descending: true) }
  let(:index) { side.instance_variable_get(:@index) }

  def levels(prices, size = 1)
    prices.map { |price| { 'price' => price, 'size' => size } }
  end

  it 'maintains ordered depth incrementally across insertions and removals' do
    original = side.ordered_levels
    expect(index).not_to receive(:sort_prices)
    side.update(levels([4]))
    expect(side.ordered_levels.map(&:price)).to eq([4, 3, 2, 1])
    side.update(levels([4.0], 0))
    expect(side.ordered_levels).to eq(original)
    expect(side.best).to equal(original.first)
  end

  it 'uses whole integer keys while retaining the supplied price' do
    side.update(levels([3.0]))
    expect(index.best).to eql(3)
    expect(side.best.price).to eql(3.0)
  end

  it 'uses the heap for best levels without scanning or materializing depth' do
    stored = side.instance_variable_get(:@levels)
    %i[each each_key each_value keys values].each { |method| expect(stored).not_to receive(method) }
    expect(index).not_to receive(:ordered_levels)
    side.update(levels([1], 2))
    expect(side.best.price).to eq(3)
    side.update(levels([3], 0))
    expect(side.best.price).to eq(2)
  end

  it 'reuses frozen depth for no-ops and replaces only changed levels' do
    original = side.ordered_levels
    expect(original).to be_frozen
    expect(index).to receive(:ordered_levels).once.and_call_original
    [[], levels([1]), levels([4], 0), levels([2], 5) + levels([2])].each do |delta|
      expect(side.update(delta)).to eq(0)
      expect(side.ordered_levels).to equal(original)
    end

    expect(side.update(levels([2], 5))).to eq(1)
    expect(side.ordered_levels.map(&:size)).to eq([1, 5, 1])
    expect(side.best).to equal(original.first)
    expect(original.map(&:size)).to eq([1, 1, 1])
  end

  it 'constructs no levels for unchanged entries or removals' do
    original = side.ordered_levels
    expect(Bitflyer::Realtime::OrderBook::Level).not_to receive(:new)

    expect(side.update(levels([1]))).to eq(0)
    expect(side.update(levels([2], 5) + levels([2, 3]))).to eq(0)
    expect(side.ordered_levels).to equal(original)
    expect(side.update(levels([1], 0))).to eq(1)
    expect(side.update(levels([2, 3, 4], 0))).to eq(2)
    expect(side.ordered_levels).to be_empty
  end

  it 'constructs only the final positive change for duplicate prices' do
    original = side.ordered_levels
    expect(Bitflyer::Realtime::OrderBook::Level).to receive(:new).with(price: 3.0, size: 4).once.and_call_original
    delta = levels([2, 3], 5) + levels([2.0], 0) + levels([3.0], 4)

    expect(side.update(delta)).to eq(2)
    expect(side.best).to be_frozen
    expect(side.best.price).to eql(3.0)
    expect(side.best.size).to eq(4)
    expect(original.first.size).to eq(1)
  end

  it 'validates even entries superseded by a later price' do
    original = side.ordered_levels
    expect { side.update(levels([2], Float::NAN) + levels([2], 1)) }.to raise_error(ArgumentError, /finite/)
    expect(side.ordered_levels).to equal(original)
  end

  it 'reuses price ordering across single and bulk size changes' do
    side = described_class.new(levels(1..100), descending: false)
    original = side.ordered_levels
    index = side.instance_variable_get(:@index)
    expect(index).not_to receive(:ordered_position)
    expect(index).not_to receive(:sort_prices)
    side.update(levels([1], 2))
    expect(side.ordered_levels.first.size).to eq(2)
    side.update(levels(100.downto(1), 3))
    expect(side.ordered_levels.map(&:price)).to eq(original.map(&:price))
    expect(side.best.size).to eq(3)
  end

  it 'applies size changes without materializing update keys or modifying the index' do
    original = side.ordered_levels
    allow(side).to receive(:level_updates).and_wrap_original do |build, delta|
      build.call(delta).tap { |updates| expect(updates).not_to receive(:keys) }
    end
    expect(side).not_to receive(:update_index)

    expect(side.update(levels([3, 2], 2) + levels([1]) + levels([4], 0))).to eq(2)
    expect(side.ordered_levels.map(&:size)).to eq([2, 2, 1])
    expect(side.ordered_levels.last).to equal(original.last)
    expect(original.map(&:size)).to eq([1, 1, 1])
  end

  it 'checks final depth before changing levels or cached depth' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 3)
    expect { described_class.new(levels(1..4), descending: true) }.to raise_error(ArgumentError, /exceeds/)
    original = side.ordered_levels
    [levels([4]), levels([3], 2) + levels([4, 5]) + levels([2], 0)].each do |delta|
      expect { side.update(delta) }.to raise_error(ArgumentError, /exceeds/)
      expect(side.ordered_levels).to equal(original)
      expect(side.best).to equal(original.first)
    end
  end

  it 'keeps the heap incremental for bulk changes to a small fraction of a deep side' do
    side = described_class.new(levels(1..1_000), descending: true)
    original = side.ordered_levels
    index = side.instance_variable_get(:@index)
    expect(index).not_to receive(:rebuild)
    expect(index).not_to receive(:ordered_position)
    side.update(levels(937..1_000, 0))
    expect(side.best.price).to eq(936)
    expect(side.ordered_levels).to eq(original.drop(64))
  end

  it 'rebuilds once for a large partial replacement and defers sorting until depth is read' do
    side = described_class.new(levels(1..100), descending: false)
    side.ordered_levels
    index = side.instance_variable_get(:@index)
    expect(index).to receive(:rebuild).once.and_call_original
    expect(index).not_to receive(:ordered_position)
    allow(index).to receive(:sort_prices).and_call_original
    side.update(levels(1..50, 0) + levels(101..150))
    expect(side.best.price).to eq(51)
    expect(index).not_to have_received(:sort_prices)
    expect(side.ordered_levels.map(&:price)).to eq((51..150).to_a)
    expect(index).to have_received(:sort_prices).once
  end

  it 'clears and repopulates in linear comparisons before resuming incremental updates' do
    depth = 1_000
    side = described_class.new(levels(1..depth), descending: false)
    index = side.instance_variable_get(:@index)
    comparisons = 0
    allow(index).to receive(:before?).and_wrap_original do |compare, *keys|
      comparisons += 1
      compare.call(*keys)
    end

    side.update(levels(1..depth, 0))
    expect(comparisons).to eq(0)
    expect(side.best).to be_nil
    expect(side.ordered_levels).to be_empty
    side.update(levels(depth.downto(1), 2))
    expect(comparisons).to be <= 2 * depth
    expect(side.best.price).to eq(1)
    repopulated = side.ordered_levels

    expect(index).not_to receive(:rebuild)
    side.update(levels([1], 0) + levels([depth + 1], 3))
    expect(side.best.price).to eq(2)
    expect(side.ordered_levels.map(&:price)).to eq((2..(depth + 1)).to_a)
    expect(repopulated.map(&:price)).to eq((1..depth).to_a)
  end
end
