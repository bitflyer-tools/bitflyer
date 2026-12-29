# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'
require_relative '../../support/realtime_transports'
require 'timeout'
require_relative '../../support/blocked_stdout'
require_relative '../../support/subscription_writes'

RSpec.describe Bitflyer::Realtime::OrderBook do
  include RealtimeTransports
  include BlockedStdout
  include SubscriptionWrites

  let(:transport) { instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, closed?: false, reconnectable?: false, close_for_shutdown: nil) }
  let(:events) { {} }
  let(:client) { Bitflyer.realtime_client }
  let(:book) { client.order_book(product_code: 'BTC_JPY') }
  let(:live_book) { book.instance_variable_get(:@order_book) }
  let(:delta) { 'lightning_board_BTC_JPY' }
  let(:snapshot) { 'lightning_board_snapshot_BTC_JPY' }

  before do
    stub_transport(transport, events)
    stub_transports(transport)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
  end

  after { client.shutdown }

  def stub_transport(socket, handlers)
    allow(socket).to receive(:send) { |_frame, &before_write| before_write ? before_write.call : true }
    capture_lifecycle(socket, handlers)
    allow(socket).to receive(:connect) { handlers.fetch(:open).call }
  end

  def frame(data, handlers = events)
    wait_for_subscription_writes(client.websocket_client) if data.start_with?('43')
    client
    handlers.fetch(:message).call(double(data: data))
  end

  def board(channel, bids: [], asks: [], handlers: events)
    sides = { bids: bids, asks: asks }.transform_values do |levels|
      levels.map { |price, size| { price: price, size: size } }
    end
    frame("42#{[channel, sides].to_json}", handlers)
  end

  def with_blocked_watchlist_write(id)
    started = Queue.new
    release = Queue.new
    allow(transport).to receive(:send).with(%(42#{id}["subscribe","watchlist"])) do |_, &before_write|
      before_write.call
      started << true
      release.pop
      true
    end

    client.subscribe(:watchlist)
    expect(started.pop(timeout: 5)).to be(true)
    yield
  ensure
    release.close
    wait_for_subscription_writes(client.websocket_client)
  end

  [nil, BigDecimal].each do |decimal_class|
    context "with decimal_class: #{decimal_class.inspect}" do
      let(:client) { Bitflyer.realtime_client(decimal_class: decimal_class) }

      it 'decodes each book event once without a raw callback, including after unsubscribe' do
        raw = Queue.new
        book
        frame('0{}')
        frame('431[null]')
        frame('432[null]')
        allow(JSON).to receive(:parse).and_call_original

        [snapshot, delta].each do |channel|
          board(channel, bids: [[100.25, 0.125]])
          expect(book.current.best_bid.size).to eql(0.125)
          client.subscribe(channel) { |message| raw << message }
          board(channel, bids: [[100.25, 0.25]])
          expect(raw.pop(timeout: 5).fetch('bids').first.fetch('size')).to be_a(decimal_class || Float)
          expect(book.current.best_bid.size).to eql(0.25)
          client.unsubscribe(channel)
          board(channel, bids: [[100.25, 0.375]])
          expect(book.current.best_bid.size).to eql(0.375)
        end

        expect(JSON).to have_received(:parse).with(anything, decimal_class: nil).exactly(6).times
        expect(JSON).to have_received(:parse).exactly(decimal_class ? 8 : 6).times
      end

      it 'uses the decoded channel for an escaped snapshot name' do
        book
        frame('0{}')
        frame('431[null]')
        frame('432[null]')
        allow(JSON).to receive(:parse).and_call_original

        frame('42[ "lightning_board_snapshot_BTC_\u004aPY",{"bids":[{"price":1,"size":0.5}],"asks":[]}]')
        expect(book.current.best_bid.size).to eql(0.5)
        expect(JSON).to have_received(:parse).once
      end

      it 'decodes a raw-only board event once with the configured precision' do
        raw = Queue.new
        client.subscribe(delta) { |message| raw << message }
        frame('0{}')
        frame('431[null]')
        allow(JSON).to receive(:parse).and_call_original

        board(delta, bids: [[100.25, 0.125]])
        expect(raw.pop(timeout: 5).fetch('bids').first.fetch('size')).to be_a(decimal_class || Float)
        expect(JSON).to have_received(:parse).once
      end

      it 'applies fractional snapshots and deltas while preserving raw callback precision' do
        raw = Queue.new
        book
        [snapshot, delta].each { |channel| client.subscribe(channel) { |message| raw << message } }
        frame('0{}')
        frame('431[null]')
        frame('432[null]')

        [snapshot, delta].zip(%w[0.1234567890123456789 0.9876543210987654321]).each do |channel, size|
          frame(%(42["#{channel}",{"bids":[{"price":100.25,"size":#{size}}],"asks":[]}]))
          expect(book).to be_ready
          expect(book.current.best_bid).to have_attributes(price: eql(100.25), size: eql(size.to_f))

          level = raw.pop(timeout: 5).fetch('bids').first
          expect(level.fetch('price')).to be_a(decimal_class || Float)
          expect(level.fetch('size')).to eql(decimal_class ? BigDecimal(size) : size.to_f)
        end
      end
    end
  end

  context 'when the runtime subscription writer cannot start' do
    let(:websocket) { client.websocket_client }
    let(:registry) { subscription_registry(websocket) }

    before { frame('0{}') }

    def fail_writer_start(&registration)
      allow(Thread).to receive(:new).and_raise(ThreadError, 'cannot start writer')
      expect(&registration).to raise_error(ThreadError, 'cannot start writer')
      allow(Thread).to receive(:new).and_call_original
    end

    it 'discards both book feeds before an unrelated subscription' do
      fail_writer_start { book }
      expect(websocket.channel_names).to be_empty
      expect(registry).not_to be_pending(delta.to_sym)
      expect(registry).not_to be_pending(snapshot.to_sym)

      client.subscribe(:ticker) {}
      wait_for_subscription_writes(websocket)
      expect(transport).to have_received(:send).with(/"subscribe"/).once
      expect(transport).to have_received(:send).with('421["subscribe","ticker"]')
    end

    it 'keeps a pending raw subscription and adds only the missing feed on retry' do
      callback = ->(_message) {}
      client.subscribe(delta, &callback)
      wait_for_subscription_writes(websocket)
      fail_writer_start { book }
      expect(websocket.channel_names).to eq([delta.to_sym])
      expect(websocket.channel_callbacks.fetch(delta.to_sym)).to equal(callback)
      expect(registry).to be_pending(delta.to_sym)
      expect(registry).not_to be_pending(snapshot.to_sym)

      book
      wait_for_subscription_writes(websocket)
      expect(transport).to have_received(:send).with(/"subscribe"/).twice
      expect(transport).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]')
    end

    it 'discards an ordinary subscription and its callback' do
      fail_writer_start { client.subscribe(:ticker) {} }
      expect(websocket.channel_callbacks).to be_empty
      expect(registry).not_to be_pending(:ticker)

      client.subscribe(:executions) {}
      wait_for_subscription_writes(websocket)
      expect(transport).to have_received(:send).with(/"subscribe"/).once
      expect(transport).to have_received(:send).with('421["subscribe","executions"]')
    end
  end

  it 'waits for a snapshot, then applies absolute sizes and removes zero-size levels in delivery order' do
    expect(book).to equal(client.order_book(product_code: 'BTC_JPY'))
    frame('0{}')
    expect(transport).to have_received(:send).with('421["subscribe","lightning_board_BTC_JPY"]').once
    expect(transport).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]').once
    frame('431[null]')

    board(delta, bids: [[7, 1]])
    expect(book).not_to be_ready
    expect(book.current).to be_nil
    board(snapshot, bids: [[8, 1], [9, 2]], asks: [[12, 3], [10, 4]])
    view = book.current
    expect(book).to be_ready
    expect(view.bids.map(&:price)).to eq([9, 8])
    expect(view.asks.map(&:price)).to eq([10, 12])
    expect(view.best_bid.size).to eq(2)
    expect(view.best_ask.size).to eq(4)
    expect(view.spread).to eql(1)
    expect(view).to be_frozen
    expect(view.bids).to be_frozen
    expect(view.asks).to be_frozen
    expect(view.bids[0]).to equal(view.best_bid)
    expect(view.asks.fetch(0)).to equal(view.best_ask)
    expect { view.bids.clear }.to raise_error(FrozenError)
    expect { view.asks.clear }.to raise_error(FrozenError)
    expect(view.best_bid).to be_frozen

    board(delta, bids: [[9.0, 0], [8, 5], [0, 10]], asks: [[10, 0], [11, 2], [0, 3]])
    expect(book.current.bids.map { |level| [level.price, level.size] }).to eq([[8, 5]])
    expect(book.current.asks.map(&:price)).to eq([11, 12])
    expect(view.bids.map(&:price)).to eq([9, 8])

    board(snapshot, asks: [[13, 1]])
    expect(book.current.bids).to be_empty
    expect(book.current.asks.map(&:price)).to eq([13])
    expect(book.current.spread).to be_nil
    expect(book.top_of_book.spread).to be_nil
  end

  it 'builds sides only for the snapshot, even across repeated invalidations' do
    expect(described_class.const_get(:Side)).to receive(:new).twice.and_call_original

    order_book = described_class.new
    order_book.replace({ 'bids' => [{ 'price' => 8, 'size' => 1 }], 'asks' => [{ 'price' => 10, 'size' => 2 }] })
    expect(order_book.current.spread).to eq(2)
    2.times { order_book.invalidate }
  end

  it 'discards both sides after a malformed replacement and preserves earlier views through recovery' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]], asks: [[10, 2]])
    view = book.current
    top = book.top_of_book

    frame(%(42["#{snapshot}",{"bids":[{"price":9,"size":3}],"asks":[{}]}]))
    expect(book).not_to be_ready
    expect(book.current).to be_nil
    expect(book.top_of_book).to be_nil

    board(delta, bids: [[9, 3]])
    expect(book).not_to be_ready

    board(snapshot, bids: [[11, 4]], asks: [[12, 5]])
    expect(book).to be_ready
    expect(book.current.bids.map(&:price)).to eq([11])
    expect(book.current.asks.map(&:price)).to eq([12])
    expect(view.bids).to eq([top.best_bid])
    expect(view.asks).to eq([top.best_ask])
    expect(top.best_bid).to have_attributes(price: 8, size: 1)
    expect(top.best_ask).to have_attributes(price: 10, size: 2)
  end

  it 'indexes whole prices as integers while exposing the last supplied price' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, asks: [[10, 1], [10.0, 2]])
    expect(book.top_of_book.best_ask.price).to eql(10.0)
    expect(book.current.asks.map(&:price)).to eql([10.0])

    board(delta, asks: [[10, 2]])
    expect(book.current.asks.map(&:price)).to eql([10])

    board(delta, asks: [[10.0, 0], [9, 1], [9.0, 3]])
    expect(book.top_of_book.best_ask.price).to eql(9.0)
    expect(book.current.asks.map { |level| [level.price, level.size] }).to eql([[9.0, 3]])

    board(delta, asks: [[9, 0]])
    expect(book.current.asks).to be_empty
  end

  it 'indexes adjacent fractional bids as floats and updates each independently' do
    book
    frame('0{}')
    frame('431[null]')
    price = 1.1
    board(snapshot, bids: [[price, 1], [price.next_float, 2]])
    expect(book.top_of_book.best_bid.price).to eql(price.next_float)
    expect(book.current.bids.map(&:price)).to eql([price.next_float, price])

    board(delta, bids: [[price, 3]])
    expect(book.current.bids.map(&:size)).to eql([2, 3])

    board(delta, bids: [[price.next_float, 0]])
    expect(book.top_of_book.best_bid.price).to eql(price)
    expect(book.current.bids.map(&:price)).to eql([price])
  end

  it 'keeps adjacent fractional prices and large integers distinct in price order' do
    book
    frame('0{}')
    frame('431[null]')
    large = 2**53
    fraction = 1.1
    board(snapshot, asks: [[large + 1, 1], [fraction.next_float, 1], [large.to_f, 1], [1, 1]])
    expect(book.current.asks.map(&:price)).to eql([1, fraction.next_float, large.to_f, large + 1])

    board(delta, asks: [[fraction, 1]])
    expect(book.current.asks.map(&:price)).to eql([1, fraction, fraction.next_float, large.to_f, large + 1])

    board(delta, asks: [[large, 0], [fraction.next_float, 0]])
    expect(book.current.asks.map(&:price)).to eql([1, fraction, large + 1])
  end

  [
    [9_007_199_254_740_992.0, 9_007_199_254_740_993, 1.0],
    [9_007_199_254_740_993, 9_007_199_254_740_992.0, -1.0],
    [9_007_199_254_740_992.0, 9_007_199_254_740_992, 0.0],
    [9.5, 10.0, 0.5]
  ].each do |bid_price, ask_price, spread|
    it "reports a spread of #{spread} for bid #{bid_price} and ask #{ask_price}" do
      book
      frame('0{}')
      frame('431[null]')
      board(snapshot, bids: [[bid_price, 1]], asks: [[ask_price, 1]])

      expect(book.current.spread).to eql(spread)
      expect(book.top_of_book.spread).to eql(spread)
    end
  end

  %w[BTC_JPY snapshot_BTC_JPY].permutation.each do |registered_product, conflicting_product|
    it "preserves both feeds for #{registered_product} when #{conflicting_product} conflicts" do
      original = client.order_book(product_code: registered_product)
      frame('0{}')
      frame('431[null]')
      channels = client.websocket_client.channel_names

      expect { client.order_book(product_code: conflicting_product) }
        .to raise_error(ArgumentError, "Order book channel already registered: #{snapshot}")
      expect(client.websocket_client.channel_names).to eq(channels)
      expect(transport).to have_received(:send).exactly(2).times
      expect(client.order_book(product_code: registered_product)).to equal(original)

      board("lightning_board_snapshot_#{registered_product}", bids: [[8, 1]])
      expect(original).to be_ready
      board("lightning_board_#{registered_product}", bids: [[8, 3]])
      expect(original.current.best_bid.size).to eq(3)
    end
  end

  it 'exposes no mutator on the handle and stays unavailable after shutdown' do
    expect(book).to be_an_instance_of(Bitflyer::Realtime::OrderBook::Handle)
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]])
    expect(book).to be_ready

    client.shutdown
    expect(book).not_to be_ready
    expect(book.current).to be_nil

    %i[replace update invalidate].each { |mutator| expect(book).not_to respond_to(mutator) }
    expect { book.replace('bids' => [{ 'price' => 200, 'size' => 1 }], 'asks' => []) }
      .to raise_error(NoMethodError)

    expect(book).not_to be_ready
    expect(book.current).to be_nil
  end

  it 'reuses the full view after empty deltas and no-op level updates' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]], asks: [[10, 2]])
    view = book.current

    board(delta)
    expect(book.current).to equal(view)
    board(delta, bids: [[8, 1]], asks: [[0, 1]])
    expect(book.current).to equal(view)
    board(delta, bids: [[8, 1], [7, 0]], asks: [[0, 1], [10, 2]])
    expect(book.current).to equal(view)
  end

  it 'materializes only the changed side after bid-only and ask-only deltas' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1], [9, 2]], asks: [[12, 3], [10, 4]])
    original = book.current

    board(delta, bids: [[8, 0], [11, 5]])
    bid_update = book.current
    expect(bid_update.bids.map(&:price)).to eq([11, 9])
    expect(bid_update.asks).to equal(original.asks)

    board(delta, asks: [[12, 0], [13, 6]])
    ask_update = book.current
    expect(ask_update.bids).to equal(bid_update.bids)
    expect(ask_update.asks.map(&:price)).to eq([10, 13])
    expect(ask_update.bids).to be_frozen
    expect(ask_update.asks).to be_frozen
    expect(ask_update.bids.first).to be_frozen
    expect(ask_update.asks.last).to be_frozen
    expect(original.bids.map(&:price)).to eq([9, 8])
    expect(original.asks.map(&:price)).to eq([10, 12])
  end

  it 'keeps both sides ordered across repeated price replacements at fixed depth' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[9, 1], [7, 2], [8, 3]], asks: [[12, 4], [10, 5], [11, 6]])
    original = book.current

    views = Array.new(2) do
      board(delta, bids: [[8, 0], [10, 7]], asks: [[11, 0], [9, 8]])
      improved = book.current
      expect(book.top_of_book.best_bid).to equal(improved.best_bid)
      expect(book.top_of_book.best_ask).to equal(improved.best_ask)

      board(delta, bids: [[10, 0], [8, 9]], asks: [[9, 0], [11, 10]])
      [improved, book.current]
    end

    views.each do |improved, restored|
      expect(improved.bids.map { |level| [level.price, level.size] }).to eq([[10, 7], [9, 1], [7, 2]])
      expect(improved.asks.map { |level| [level.price, level.size] }).to eq([[9, 8], [10, 5], [12, 4]])
      expect(restored.bids.map { |level| [level.price, level.size] }).to eq([[9, 1], [8, 9], [7, 2]])
      expect(restored.asks.map { |level| [level.price, level.size] }).to eq([[10, 5], [11, 10], [12, 4]])
      expect(improved).to be_frozen
      expect(improved.bids).to be_frozen
      expect(improved.asks).to be_frozen
    end
    expect(original.bids.map { |level| [level.price, level.size] }).to eq([[9, 1], [8, 3], [7, 2]])
    expect(original.asks.map { |level| [level.price, level.size] }).to eq([[10, 5], [11, 6], [12, 4]])
  end

  it 'preserves earlier views across a partial replacement at the depth limit' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 100)
    book
    frame('0{}')
    frame('431[null]')
    original_prices = (1..100).map { |n| 100 + (2 * n) }
    board(snapshot, bids: [[99, 1], [100, 2]], asks: original_prices.reverse.map { |price| [price, 1] })
    original = book.current
    removed, retained = original_prices.partition { |price| price <= 200 }
    added = removed.map { |price| price - 1 }
    board(delta, asks: removed.map { |price| [price, 0] } + added.reverse.map { |price| [price, 2] })

    top = book.top_of_book
    expect(top.best_bid.price).to eq(100)
    expect(top.best_ask.price).to eq(101)
    expect(top.best_ask.size).to eq(2)

    updated = book.current
    expect(updated.best_bid).to equal(top.best_bid)
    expect(updated.best_ask).to equal(top.best_ask)
    expect(updated.bids).to equal(original.bids)
    expect(updated.asks.map(&:price)).to eq(added + retained)
    expect(updated.asks).to be_frozen
    expect(book.current).to equal(updated)
    expect(original.asks.map { |level| [level.price, level.size] }).to eq(original_prices.map { |price| [price, 1] })
    expect(original.best_ask.price).to eq(102)
    expect(original.asks).to be_frozen
  end

  it 'preserves price order and earlier views across bulk size changes' do
    book
    frame('0{}')
    frame('431[null]')
    bid_prices = 100.downto(1).to_a
    ask_prices = (101..200).to_a
    board(snapshot, bids: bid_prices.reverse.map { |price| [price, 1] },
                    asks: ask_prices.reverse.map { |price| [price, 1] })
    original = book.current
    original_top = book.top_of_book

    [2, 3].each do |size|
      bids = bid_prices.map { |price| [price, size] }
      asks = ask_prices.map { |price| [price, size] }
      board(delta, bids: bids.reverse, asks: asks.reverse)
      top = book.top_of_book
      expect(top.best_bid).to have_attributes(price: 100, size: size)
      expect(top.best_ask).to have_attributes(price: 101, size: size)

      view = book.current
      expect(view.bids.map { |level| [level.price, level.size] }).to eq(bids)
      expect(view.asks.map { |level| [level.price, level.size] }).to eq(asks)
      expect(view.best_bid).to equal(top.best_bid)
      expect(view.best_ask).to equal(top.best_ask)
      expect(view).to be_frozen
      expect(view.bids).to be_frozen
      expect(view.asks).to be_frozen
      expect(view.best_bid).to be_frozen
      expect(view.best_ask).to be_frozen
    end

    expect(original.bids.map { |level| [level.price, level.size] }).to eq(bid_prices.map { |price| [price, 1] })
    expect(original.asks.map { |level| [level.price, level.size] }).to eq(ask_prices.map { |price| [price, 1] })
    expect(original_top.best_bid.size).to eq(1)
    expect(original_top.best_ask.size).to eq(1)
  end

  it 'clears both cached sides on snapshot replacement and invalidation' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]], asks: [[10, 2]])
    original = book.current

    board(snapshot, bids: [[8, 1]], asks: [[11, 2]])
    replacement = book.current
    expect(replacement.bids).not_to equal(original.bids)
    expect(replacement.bids.map(&:price)).to eq([8])
    expect(replacement.asks.map(&:price)).to eq([11])

    live_book.invalidate
    expect(book.current).to be_nil
    board(delta, bids: [[12, 1]], asks: [[13, 1]])
    expect(book.current).to be_nil
    board(snapshot, bids: [[9, 1]])
    expect(book.current.bids.map(&:price)).to eq([9])
    expect(book.current.asks).to be_empty
  end

  it 'reuses the top after unrelated deltas' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1], [9, 2]], asks: [[12, 3], [10, 4]])
    top = book.top_of_book

    board(delta, bids: [[8, 5]])
    expect(book.top_of_book).to equal(top)
    board(delta, asks: [[12, 6]])
    expect(book.top_of_book).to equal(top)
  end

  it 'replaces a removed best price with the next best on either side' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[7, 1], [8, 2], [9, 3]], asks: [[12, 1], [11, 2], [10, 3]])
    before = book.top_of_book

    board(delta, bids: [[9, 0]])
    expect(book.top_of_book.best_bid.price).to eq(8)
    board(delta, bids: [[8, 0]])
    expect(book.top_of_book.best_bid.price).to eq(7)
    board(delta, bids: [[7, 0]])
    expect(book.top_of_book.best_bid).to be_nil

    board(delta, asks: [[10, 0]])
    expect(book.top_of_book.best_ask.price).to eq(11)
    board(delta, asks: [[11, 0]])
    expect(book.top_of_book.best_ask.price).to eq(12)
    board(delta, asks: [[12, 0]])
    expect(book.top_of_book.best_ask).to be_nil

    board(delta, bids: [[5, 1]], asks: [[6, 1]])
    top = book.top_of_book
    expect(top.best_bid.price).to eq(5)
    expect(top.best_ask.price).to eq(6)
    expect(top).to be_frozen
    expect(before.best_bid.price).to eq(9)
    expect(before.best_ask.price).to eq(10)
  end

  it 'reads immutable best levels after deltas and snapshot replacement without building sorted depth' do
    expect_any_instance_of(described_class::PriceIndex).not_to receive(:ordered_levels)
    book
    frame('0{}')
    frame('431[null]')
    expect(book.top_of_book).to be_nil
    board(snapshot, bids: [[8, 1], [9, 2]], asks: [[12, 3], [10, 4]])
    before_delta = book.top_of_book

    board(delta, bids: [[9.0, 0]])
    top = book.top_of_book
    expect([top.best_bid.price, top.best_ask.price, top.spread]).to eq([8, 10, 2])
    expect(top).to be_frozen
    expect(before_delta.best_bid.price).to eq(9)

    board(delta, asks: [[10, 6]])
    expect(book.top_of_book.best_ask.size).to eq(6)
    expect(top.best_ask.size).to eq(4)

    board(delta, bids: [[8, 0]])
    top = book.top_of_book
    expect(top.best_bid).to be_nil
    expect(top.best_ask.price).to eq(10)
    expect(top.spread).to be_nil

    board(delta, bids: [[7, 1], [9, 2]], asks: [[9.5, 3]])
    improved = book.top_of_book
    expect([improved.best_bid.price, improved.best_ask.price, improved.spread]).to eq([9, 9.5, 0.5])
    expect(improved.best_bid).to be_frozen
    expect(improved.best_ask).to be_frozen

    board(delta, bids: [[11, 2], [11.0, 0], [9, 0], [7, 4]], asks: [[9.5, 0]])
    replacement = book.top_of_book
    expect([replacement.best_bid.price, replacement.best_bid.size, replacement.best_ask.price]).to eq([7, 4, 10])
    expect([improved.best_bid.price, improved.best_ask.price]).to eq([9, 9.5])

    board(snapshot, asks: [[15, 2]])
    top = book.top_of_book
    expect(top.best_bid).to be_nil
    expect(top.best_ask.price).to eq(15)
    expect(top.spread).to be_nil
  end

  it 'delivers raw deltas in order while an invalidated book waits for a valid snapshot' do
    book
    raw = Queue.new
    client.subscribe(delta) { |message| raw << message }
    frame('0{}')
    frame('431[null]')
    frame('432[null]')
    board(snapshot, bids: [[100, 1]], asks: [[110, 1]])
    expect(book).to be_ready

    malformed = { bids: [{ price: 105, size: -1 }], asks: [] }
    with_blocked_stdout do
      frame("42#{[delta, malformed].to_json}")
      expect(book).not_to be_ready
      expect(book.current).to be_nil

      board(delta, bids: [[106, 1]])
    end
    expect(book).not_to be_ready
    expect(book.current).to be_nil
    expect(raw.pop(timeout: 5)).to eq(JSON.parse(malformed.to_json))
    expect(raw.pop(timeout: 5)).to eq('bids' => [{ 'price' => 106, 'size' => 1 }], 'asks' => [])

    board_message = { bids: [{ price: 105, size: 1 }], asks: [{}] }
    frame("42#{[snapshot, board_message].to_json}")
    expect(book.current).to be_nil

    board(snapshot, bids: [[101, 1]], asks: [[111, 1]])
    expect(book).to be_ready
    expect(book.current.bids.map(&:price)).to eq([101])
    expect(book.current.asks.map(&:price)).to eq([111])

    board(delta, bids: [[102, 2]])
    expect(book.current.best_bid.price).to eq(102)
    expect(raw.pop(timeout: 5)).to eq('bids' => [{ 'price' => 102, 'size' => 2 }], 'asks' => [])
  end

  %i[bids asks].each do |side|
    it "rejects an empty object in #{side} until a valid snapshot arrives" do
      book
      frame('0{}')
      frame('431[null]')

      [snapshot, delta].each do |channel|
        board(snapshot, bids: [[100, 1]], asks: [[110, 1]])
        expect(book.current.best_bid.price).to eq(100)
        expect(book.top_of_book.best_ask.price).to eq(110)
        malformed = { bids: [{ price: 105, size: 1 }], asks: [{ price: 115, size: 1 }] }
        malformed[side] = {}

        frame("42#{[channel, malformed].to_json}")
        expect(book).not_to be_ready
        expect(book.current).to be_nil
        expect(book.top_of_book).to be_nil

        board(delta, bids: [[106, 1]])
        expect(book).not_to be_ready

        board(snapshot)
        expect(book).to be_ready
        expect(book.current.bids).to be_empty
        expect(book.current.asks).to be_empty
        board(delta)
        expect(book).to be_ready
      end
    end
  end

  {
    'an overflowing price' => '{"price":1e309,"size":1}',
    'an overflowing size' => '{"price":100,"size":1e309}',
    'an integer price above the 64-bit limit' => %({"price":#{2**64},"size":1}),
    'an integer size above the 64-bit limit' => %({"price":100,"size":#{2**64}}),
    'a negative price' => '{"price":-100,"size":1}',
    'a negative size' => '{"price":100,"size":-1}',
    'a negative size at a zero price' => '{"price":0,"size":-1}',
    'a string price' => '{"price":"100","size":1}',
    'a null size' => '{"price":100,"size":null}'
  }.each do |description, invalid_level|
    it "rejects #{description} in snapshots and deltas and recovers on a valid snapshot" do
      book
      frame('0{}')
      frame('431[null]')

      [snapshot, delta].each do |channel|
        board(snapshot, bids: [[99, 1.5]])
        expect(book.current.best_bid.size).to eq(1.5)
        expect(book.top_of_book.best_bid.price).to eq(99)
        invalid_board = %({"bids":[{"price":101,"size":2}],"asks":[#{invalid_level}]})

        frame(%(42["#{channel}",#{invalid_board}]))
        expect(book).not_to be_ready
        expect(book.current).to be_nil
        expect(book.top_of_book).to be_nil

        board(delta, bids: [[102, 2]])
        expect(book).not_to be_ready
      end

      board(snapshot, bids: [[103.5, 0.5]])
      expect(book).to be_ready
      expect(book.current.bids.map(&:price)).to eq([103.5])
      board(delta, bids: [[103.5, 0.0], [0, 1]])
      expect(book.current.bids).to be_empty
    end
  end

  it 'accepts integer prices and sizes at the 64-bit limit' do
    book
    frame('0{}')
    frame('431[null]')

    max_integer = (2**64) - 1
    board(snapshot, bids: [[max_integer, max_integer]])
    expect(book.top_of_book.best_bid).to have_attributes(price: max_integer, size: max_integer)

    board(delta, bids: [[max_integer, 0]])
    expect(book).to be_ready
    expect(book.current.bids).to be_empty
  end

  it 'invalidates before notifying disconnect and waits for a new snapshot on the replacement connection' do
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]])
    expect(book.top_of_book.best_bid.price).to eq(8)
    at_disconnect = Queue.new
    client.disconnected = ->(_error) { at_disconnect << [book.current, book.top_of_book] }
    events.fetch(:close).call(nil)
    expect(Timeout.timeout(5) { at_disconnect.pop }).to eq([nil, nil])
    board(snapshot, bids: [[9, 1]])
    expect(book.current).to be_nil

    replacement = instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, close_for_shutdown: nil)
    replacement_events = {}
    stub_transport(replacement, replacement_events)
    allow(transport).to receive(:reconnectable?).and_return(true)
    stub_transports(replacement)
    client.websocket_client.reconnect
    frame('0{}', replacement_events)
    expect(replacement).to have_received(:send).with('421["subscribe","lightning_board_BTC_JPY"]').once
    expect(replacement).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]').once
    board(snapshot, bids: [[9, 1]], handlers: replacement_events)
    expect(book.current).to be_nil
    frame('431[null]', replacement_events)
    board(delta, bids: [[9, 1]], handlers: replacement_events)
    board(snapshot, bids: [[9, 1]])
    expect(book.current).to be_nil

    board(snapshot, asks: [[10, 1]], handlers: replacement_events)
    expect(book.current.bids).to be_empty
    expect(book.current.best_ask.price).to eq(10)
    expect(book.top_of_book.best_ask.price).to eq(10)
    client.shutdown
    expect(book.top_of_book).to be_nil
    expect(book.current).to be_nil
  end

  it 'discards a staged snapshot and delta on reconnect' do
    book
    frame('0{}')
    frame('432[null]')
    board(snapshot, bids: [[8, 1]])
    board(delta, bids: [[8, 2]])

    replacement = instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, close_for_shutdown: nil)
    replacement_events = {}
    stub_transport(replacement, replacement_events)
    allow(transport).to receive(:reconnectable?).and_return(true)
    stub_transports(replacement)
    client.websocket_client.reconnect
    frame('0{}', replacement_events)
    frame('431[null]')
    frame('431[null]', replacement_events)
    frame('432[null]', replacement_events)
    board(delta, bids: [[8, 3]], handlers: replacement_events)
    expect(book).not_to be_ready
    expect(book.current).to be_nil

    board(snapshot, bids: [[9, 1]], handlers: replacement_events)
    expect(book.current.bids.map(&:price)).to eq([9])
  end

  it 'discards snapshots received while the delta subscription is queued behind another write' do
    client.subscribe(snapshot)
    frame('0{}')
    frame('431[null]')
    with_blocked_watchlist_write(2) do
      book
      board(snapshot, bids: [[100, 1]])
    end
    frame('433[null]')

    expect(book).not_to be_ready
    expect(book.current).to be_nil
    board(snapshot, bids: [[99, 2]])
    expect(book.current.best_bid).to have_attributes(price: 99, size: 2)
  end

  it 'ignores snapshots while the replacement subscription is queued and the explicit delta subscription survives' do
    raw = Queue.new
    client.board_btc_jpy = ->(message) { raw << message }
    book
    frame('0{}')
    frame('431[null]')
    frame('432[null]')
    board(snapshot, bids: [[101, 1]])
    expect(book).to be_ready

    fresh = with_blocked_watchlist_write(3) do
      client.release_order_book(product_code: 'BTC_JPY')
      replacement = client.order_book(product_code: 'BTC_JPY')
      board(snapshot, bids: [[100, 1]])
      expect(replacement).not_to be_ready
      expect(replacement.current).to be_nil
      replacement
    end

    expect(transport).to have_received(:send).with('424["subscribe","lightning_board_snapshot_BTC_JPY"]').once
    board(snapshot, bids: [[99, 2]])
    expect(fresh).to be_ready
    expect(fresh.current.best_bid).to have_attributes(price: 99, size: 2)
    board(delta, bids: [[99, 3]])
    expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 99, 'size' => 3 }])
    expect(fresh.current.best_bid.size).to eq(3)
    expect(book.current).to be_nil
  end

  it 'waits for the delta acknowledgement while an existing snapshot callback keeps receiving updates' do
    frame('0{}')
    raw = Queue.new
    client.board_snapshot_btc_jpy = ->(message) { raw << message }
    book
    eth = client.order_book(product_code: 'ETH_JPY')
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('421["subscribe","lightning_board_snapshot_BTC_JPY"]').once
    frame('431[null]')

    board(snapshot, bids: [[8, 1]])
    expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 8, 'size' => 1 }])
    board(delta, bids: [[8, 4], [7, 2]])
    board(delta, bids: [[8, 0], [7, 3]])
    expect(book).not_to be_ready
    expect(book.current).to be_nil
    expect(book.top_of_book).to be_nil
    frame('432[null]')
    expect(book).to be_ready
    expect(book.current.bids.map { |level| [level.price, level.size] }).to eq([[7, 3]])
    board(delta, asks: [[10, 2]])
    expect(book.current.best_ask).to have_attributes(price: 10, size: 2)

    board(snapshot, bids: [[9, 1]])
    board(delta, bids: [[9, 4]])
    expect(book.current.best_bid.size).to eq(4)
    expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 9, 'size' => 1 }])
    board('lightning_board_snapshot_ETH_JPY', bids: [[6, 1]])
    expect(eth).not_to be_ready

    drained = Queue.new
    client.ticker_btc_jpy = ->(_message) { drained << true }
    client.unsubscribe(snapshot)
    board(snapshot, bids: [[10, 1]])
    frame('433[null]')
    board('lightning_board_snapshot_ETH_JPY', bids: [[6, 1]])
    frame('42["lightning_ticker_BTC_JPY",{}]')
    expect(drained.pop(timeout: 5)).to be(true)
    expect(raw).to be_empty
    expect(book.current.best_bid.price).to eq(10)
    expect(eth.current.best_bid.price).to eq(6)
  end

  it 'shares both generated board subscriptions with a managed book through release' do
    client.board_btc_jpy = ->(_message) {}
    book
    client.board_snapshot_btc_jpy = ->(_message) {}
    expect(client.websocket_client.channel_names).to contain_exactly(delta.to_sym, snapshot.to_sym)

    client.release_order_book(product_code: 'BTC_JPY')
    expect(client.websocket_client.channel_names).to contain_exactly(delta.to_sym, snapshot.to_sym)
  end

  it 'releases depth and the unshared feed while preserving the raw snapshot callback' do
    book
    raw = Queue.new
    client.subscribe(snapshot) { |message| raw << message }
    frame('0{}')
    frame('431[null]')
    frame('432[null]')
    board(snapshot, bids: [[8, 1]])
    expect(book).to be_ready
    expect(raw.pop(timeout: 5)).not_to be_nil

    2.times { client.release_order_book(product_code: 'BTC_JPY') }
    wait_for_subscription_writes(client.websocket_client)
    expect(client.websocket_client.channel_names).to eq([snapshot.to_sym])
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_board_BTC_JPY"]').once
    expect(transport).not_to have_received(:send).with('42["unsubscribe","lightning_board_snapshot_BTC_JPY"]')
    expect(book).not_to be_ready
    expect(book.current).to be_nil
    expect(book.top_of_book).to be_nil

    board(snapshot, bids: [[9, 1]])
    board(delta, bids: [[9, 2]])
    expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 9, 'size' => 1 }])
    expect(book).not_to be_ready

    fresh = client.order_book(product_code: 'BTC_JPY')
    wait_for_subscription_writes(client.websocket_client)
    expect(fresh).not_to equal(book)
    expect(transport).to have_received(:send).with('423["subscribe","lightning_board_BTC_JPY"]').once
    expect(transport).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]').once
    frame('433[null]')
    board(delta, bids: [[10, 1]])
    expect(fresh.current).to be_nil
    board(snapshot, bids: [[11, 1]])
    expect(fresh.current.best_bid.price).to eq(11)
    expect(book.current).to be_nil
  end

  it 'keeps a blockless subscription after release until explicitly unsubscribed' do
    client.subscribe(delta)
    book
    frame('0{}')
    frame('431[null]')
    frame('432[null]')
    board(snapshot, bids: [[8, 1]])
    expect(book).to be_ready

    client.release_order_book(product_code: 'BTC_JPY')
    wait_for_subscription_writes(client.websocket_client)
    expect(book).not_to be_ready
    expect(client.websocket_client.channel_names).to eq([delta.to_sym])
    expect(client.websocket_client.channel_callbacks).to eq(delta.to_sym => nil)
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_board_snapshot_BTC_JPY"]').once
    expect(transport).not_to have_received(:send).with('42["unsubscribe","lightning_board_BTC_JPY"]')

    client.unsubscribe(snapshot)
    client.unsubscribe(delta)
    wait_for_subscription_writes(client.websocket_client)
    expect(client.websocket_client.channel_names).to be_empty
    expect(client.websocket_client.channel_callbacks).to be_empty
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_board_snapshot_BTC_JPY"]').once
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_board_BTC_JPY"]').once
  end

  it 'restores only the active order books on reconnect after watchlist churn' do
    frame('0{}')
    20.times do |index|
      product = "PRODUCT_#{index}"
      client.order_book(product_code: product)
      wait_for_subscription_writes(client.websocket_client)
      client.release_order_book(product_code: product)
    end
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with(/"unsubscribe","lightning_board_(snapshot_)?PRODUCT_/).exactly(40).times
    book
    expect(client.websocket_client.channel_names).to eq([delta.to_sym, snapshot.to_sym])

    replacement = instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, close_for_shutdown: nil)
    replacement_events = {}
    stub_transport(replacement, replacement_events)
    allow(transport).to receive(:reconnectable?).and_return(true)
    stub_transports(replacement)
    client.websocket_client.reconnect
    frame('0{}', replacement_events)

    expect(replacement).to have_received(:send).with(/"subscribe"/).twice
    expect(replacement).to have_received(:send).with('421["subscribe","lightning_board_BTC_JPY"]').once
    expect(replacement).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]').once
  end

  it 'releases books before setup without sending subscription commands' do
    client.release_order_book(product_code: 'UNKNOWN')
    book
    client.release_order_book(product_code: 'BTC_JPY')
    frame('0{}')

    expect(client.websocket_client.channel_names).to be_empty
    expect(transport).not_to have_received(:send).with(/"(un)?subscribe"/)
  end

  it 'completes setup when a released book supplied the only pending subscriptions' do
    ready = Queue.new
    client.ready = -> { ready << true }
    book
    frame('0{}')
    expect(ready).to be_empty

    client.release_order_book(product_code: 'BTC_JPY')
    expect(ready.pop(timeout: 5)).to be(true)
    frame('431[null]')
    frame('432[null]')
    expect(transport).to have_received(:send).with(/"unsubscribe","lightning_board_/).twice
    expect(client.websocket_client.channel_names).to be_empty
  end

  it 'closes when a book with pending setup subscriptions is released at the deadline' do
    now = 100_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    ready = spy('ready callback')
    client.ready = ready
    book
    frame('0{}')
    expect(transport).to receive(:close)

    now += 10_000
    client.release_order_book(product_code: 'BTC_JPY')

    expect(client.websocket_client.channel_names).to be_empty
    expect(transport).not_to have_received(:send).with(/"unsubscribe"/)
    expect(ready).not_to have_received(:call)
  end

  it 'keeps applying board updates while the callback queue is full' do
    stub_const('Bitflyer::Realtime::WebSocketClient::CALLBACK_QUEUE_LIMIT', 1)
    started = Queue.new
    release = Queue.new
    client.ticker_btc_jpy = lambda do |_message|
      started << true
      release.pop
    end
    client.subscribe(delta) { |_message| }
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]])
    frame('42["lightning_ticker_BTC_JPY",{}]')
    expect(started.pop(timeout: 5)).to be(true)

    board(delta, bids: [[8, 2]])
    board(delta, bids: [[8, 3]])

    expect(book.current.best_bid.size).to eq(3)
  ensure
    release.close
  end

  { 'addition first' => [[5_001, 1], [1, 0]], 'removal first' => [[1, 0], [5_001, 1]] }.each do |order, entries|
    it "keeps a full book ready when a delta replaces a bid with the #{order}" do
      book
      frame('0{}')
      frame('431[null]')
      board(snapshot, bids: (1..5_000).map { |price| [price, 1] }, asks: [[5_002, 1]])
      asks = book.current.asks

      board(delta, bids: entries)

      expect(book).to be_ready
      expect(book.current.bids.size).to eq(5_000)
      expect(book.current.bids.last.price).to eq(2)
      expect(book.current.asks).to equal(asks)
      expect(book.top_of_book.best_bid.price).to eq(5_001)
    end
  end

  it 'uses the last update for each distinct price when counting and applying ask changes' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 2)
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, asks: [[8, 1], [9, 1]])

    board(delta, asks: [[7, 1], [6, 1], [7.0, 3], [8, 2], [9, 0], [6.0, 0], [8.0, 0], [9.0, 4]])

    expect(book).to be_ready
    expect(book.current.asks.map { |level| [level.price, level.size] }).to eq([[7.0, 3], [9.0, 4]])
    expect(book.top_of_book.best_ask.price).to eq(7.0)
  end

  it 'builds both snapshot heaps within a linear comparison bound and supports subsequent deltas' do
    comparisons = 0
    allow_any_instance_of(described_class::PriceIndex).to receive(:before?).and_wrap_original do |compare, *keys|
      comparisons += 1
      compare.call(*keys)
    end
    depth = 1_000
    book
    frame('0{}')
    frame('431[null]')
    bids = (1..depth).map { |price| [price, 1] }
    asks = (2 * depth).downto(depth + 1).map { |price| [price, 1] }

    board(snapshot, bids: bids, asks: asks)

    expect(comparisons).to be <= 4 * depth
    expect(book.top_of_book.best_bid.price).to eq(depth)
    expect(book.top_of_book.best_ask.price).to eq(depth + 1)

    board(delta, bids: [[depth, 0], [depth - 2, 0]], asks: [[depth + 1, 0], [depth + 3, 0]])
    expect(book.top_of_book.best_bid.price).to eq(depth - 1)
    expect(book.top_of_book.best_ask.price).to eq(depth + 2)

    board(delta, bids: [[depth, 2]], asks: [[depth + 1, 3]])
    expect(book.top_of_book.best_bid.size).to eq(2)
    expect(book.top_of_book.best_ask.size).to eq(3)
  end

  it 'rejects a bulk replacement that exceeds the final depth limit' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 64)
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: (1..64).map { |price| [price, 1] })

    board(delta, bids: (1..32).map { |price| [price, 0] } + (65..97).map { |price| [price, 2] })

    expect(book).not_to be_ready
    expect(book.current).to be_nil
  end

  it 'checks snapshot depth after resolving duplicate prices and filtering zero sizes' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 2)
    book
    frame('0{}')
    frame('431[null]')

    board(snapshot, bids: [[8, 1], [9, 1], [10, 1], [10.0, 0], [9.0, 2], [0, 1], [7, 0]],
                    asks: [[12, 1], [11, 1], [11.0, 0], [10, 1], [11, 3], [10.0, 0]])

    expect(book.current.bids.map { |level| [level.price, level.size] }).to eql([[9.0, 2], [8, 1]])
    expect(book.top_of_book.best_bid.price).to eql(9.0)
    expect(book.current.asks.map { |level| [level.price, level.size] }).to eql([[11, 3], [12, 1]])
    expect(book.top_of_book.best_ask.price).to eql(11)
  end

  it 'invalidates the book when deltas push a side past the configured level limit and recovers on a valid snapshot' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 2)
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1], [9, 2]])
    expect(book).to be_ready

    board(delta, bids: [[10, 1], [8, 0], [8, 3], [7, 0]])
    expect(book).not_to be_ready
    expect(book.current).to be_nil

    board(delta, bids: [[11, 1]])
    expect(book).not_to be_ready

    board(snapshot, bids: [[8, 1]])
    expect(book).to be_ready
    expect(book.current.bids.map(&:price)).to eq([8])
  end

  it 'allows single-level replacements and removals at the depth limit but rejects a new price' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 1)
    book
    frame('0{}')
    frame('431[null]')
    board(snapshot, bids: [[8, 1]])

    board(delta, bids: [[8.0, 2]])
    expect(book.top_of_book.best_bid).to have_attributes(price: eql(8.0), size: 2)

    board(delta, bids: [[8, 0]])
    expect(book).to be_ready
    expect(book.current.bids).to be_empty
    expect(book.top_of_book.best_bid).to be_nil

    board(delta, bids: [[9, 1]])
    expect(book.top_of_book.best_bid.price).to eq(9)

    board(delta, bids: [[10, 1]])
    expect(book).not_to be_ready
    expect(book.current).to be_nil
  end

  it 'invalidates the book when a single snapshot exceeds the configured level limit' do
    stub_const('Bitflyer::Realtime::OrderBook::MAX_LEVELS_PER_SIDE', 2)
    book
    frame('0{}')
    frame('431[null]')

    board(snapshot, bids: [[8, 1], [9, 1], [10, 1]])
    expect(book).not_to be_ready
    expect(book.current).to be_nil

    board(snapshot, bids: [[8, 1]])
    expect(book).to be_ready
    expect(book.current.bids.map(&:price)).to eq([8])
  end

  it 'keeps the book uninitialized when the delta subscription is rejected' do
    book
    frame('0{}')
    frame('431["subscription rejected"]')
    frame('432[null]')
    board(snapshot, bids: [[8, 1]])
    expect(book.current).to be_nil
  end

  %i[delta snapshot].each do |feed|
    it "waits for a fresh snapshot after a #{feed} event without a payload" do
      book
      frame('0{}')
      frame('431[null]')
      board(snapshot, bids: [[8, 1]])
      expect(book).to be_ready

      frame(%(42["#{public_send(feed)}"]))
      expect(book).not_to be_ready
      expect(book.current).to be_nil
      expect(book.top_of_book).to be_nil

      board(delta, bids: [[9, 1]])
      expect(book).not_to be_ready
      board(snapshot, bids: [[7, 1]])
      expect(book).to be_ready
      expect(book.current.best_bid.price).to eq(7)
    end

    %i[rejected acknowledgment_first monitor_first].each do |failure|
      it "retries only the failed #{feed} feed through order_book (#{failure})" do
        now = 100_000
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
        failures = Queue.new
        client.subscription_failed = ->(channel, error) { failures << [channel, error] }
        failed_channel = public_send(feed)
        failed_id, acknowledged_id = feed == :delta ? [1, 2] : [2, 1]
        raw = Queue.new
        websocket = client.websocket_client
        frame('0{}')
        book
        client.subscribe(failed_channel) { |message| raw << message }
        callbacks = websocket.channel_callbacks
        frame("43#{acknowledged_id}[null]")
        if feed == :snapshot
          board(snapshot, bids: [[7, 1]])
          expect(book).to be_ready
          expect(book.current.best_bid.price).to eq(7)
          expect(book.top_of_book.best_bid.price).to eq(7)
          expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 7, 'size' => 1 }])
        else
          board(snapshot, bids: [[7, 1]])
          board(delta, bids: [[7, 2]])
          expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 7, 'size' => 2 }])
        end

        if failure == :rejected
          frame("43#{failed_id}#{['subscription rejected'].to_json}")
        else
          allow(transport).to receive(:open?).and_return(true)
          now += 10_000
          subscriptions = websocket.instance_variable_get(:@subscriptions)
          subscriptions.expire(transport) if failure == :monitor_first
          frame("43#{failed_id}[null]")
          subscriptions.expire(transport)
        end

        error = failure == :rejected ? 'subscription rejected' : 'Timed out waiting for subscription acknowledgment'
        expect(failures.pop(timeout: 5)).to eq([failed_channel.to_sym, error])
        expect(book).not_to be_ready
        expect(book.current).to be_nil
        expect(book.top_of_book).to be_nil
        if feed == :snapshot
          board(snapshot, bids: [[6, 1]])
          expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 6, 'size' => 1 }])
          expect(book).not_to be_ready
        end

        expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)
        expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)
        wait_for_subscription_writes(client.websocket_client)
        expect(transport).to have_received(:send).with("423#{['subscribe', failed_channel].to_json}").once
        frame('433[null]')
        expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)
        expect(websocket.channel_callbacks).to eq(callbacks)
        expect(transport).to have_received(:send).with(/\A42\d+\["subscribe",/).exactly(3).times

        expect(book).not_to be_ready
        expect(book.current).to be_nil
        expect(book.top_of_book).to be_nil
        board(snapshot, bids: [[8, 1]])
        expect(book).to be_ready
        board(delta, bids: [[8, 2]])
        expect(book.current.best_bid.size).to eq(2)
        expect(raw.pop(timeout: 5).fetch('bids')).to eq([{ 'price' => 8, 'size' => feed == :delta ? 2 : 1 }])
        expect(failures).to be_empty
      end
    end
  end
end
