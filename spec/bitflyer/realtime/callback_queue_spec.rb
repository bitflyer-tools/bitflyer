# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime.const_get(:CallbackQueue) do
  subject(:queue) { described_class.new }

  before do
    stub_const("#{described_class}::CALLBACK_QUEUE_LIMIT", 2)
    stub_const("#{described_class}::CALLBACK_PAYLOAD_LIMIT", 8)
    stub_const("#{described_class}::FAILURE_NOTIFICATION_QUEUE_LIMIT", 1)
    stub_const("#{described_class}::FAILURE_NOTIFICATION_PAYLOAD_LIMIT", 4)
  end

  def entry(kind, bytes, channel = nil)
    described_class::Entry.new(kind:, bytes:, channel:, message: nil, socket: nil)
  end

  it 'keeps equal entries distinct in a single FIFO with ready and failure notifications' do
    entries = [entry(:market_data, 3, :ticker), entry(:ready, 0),
               entry(:subscription_failed, 4), entry(:market_data, 3, :ticker)]
    entries.each { |event| queue.push(event) }

    expect(queue.available_bytes(:market_data)).to eq(2)
    expect(queue.available_bytes(:subscription_failed)).to eq(0)
    entries.each { |event| expect(queue.shift).to equal(event) }
    expect(queue.shift).to be_nil
    expect(queue).to be_empty
  end

  it 'checks count and byte limits independently and restores capacity on dequeue' do
    queue.push(entry(:market_data, 7, :ticker))
    expect(queue.fits?(:market_data, 2)).to be(false)
    expect(queue.fits?(:market_data, 1)).to be(true)
    expect(queue.fits?(:subscription_failed, 5)).to be(false)
    expect(queue.fits?(:subscription_failed, 4)).to be(true)

    queue.push(entry(:subscription_failed, 1))
    expect(queue.fits?(:subscription_failed, 1)).to be(false)
    expect(queue.fits?(:market_data, 1)).to be(true)
    queue.shift
    expect(queue.fits?(:market_data, 8)).to be(true)
    expect(queue.available_bytes(:subscription_failed)).to eq(3)
    queue.shift
    expect(queue.fits?(:subscription_failed, 4)).to be(true)
  end

  it 'immediately releases only the pending entries for a discarded channel by kind' do
    kept = entry(:market_data, 3, :kept)
    queue.push(entry(:market_data, 1, :removed))
    queue.shift
    queue.push(entry(:market_data, 5, :removed))
    queue.push(kept)
    queue.push(entry(:subscription_failed, 4, :removed))
    expect(queue.full?(:market_data)).to be(true)

    queue.discard_channel(:removed)
    expect(queue.fits?(:market_data, 5)).to be(true)
    expect(queue.available_bytes(:market_data)).to eq(5)
    expect(queue.fits?(:subscription_failed, 4)).to be(true)
    expect(queue.shift).to equal(kept)
    expect(queue).to be_empty
  end

  it 'clears the FIFO, channel index and both budgets' do
    queue.push(entry(:market_data, 4, :ticker))
    queue.push(entry(:market_data, 4, :ticker))
    queue.push(entry(:ready, 0))
    queue.push(entry(:subscription_failed, 4))
    queue.clear
    queue.discard_channel(:ticker)

    expect(queue).to be_empty
    expect(queue.available_bytes(:market_data)).to eq(8)
    expect(queue.fits?(:market_data, 8)).to be(true)
    expect(queue.fits?(:subscription_failed, 4)).to be(true)
  end

  it 'visits only pending entries for the canceled channels' do
    channels = Array.new(512) { |index| :"ticker_#{index}" }
    stub_const("#{described_class}::CALLBACK_QUEUE_LIMIT", channels.size)
    stub_const("#{described_class}::CALLBACK_PAYLOAD_LIMIT", channels.size)
    channels.each { |channel| queue.push(entry(:market_data, 1, channel)) }
    visits = 0
    trace = TracePoint.new(:b_call) do |event|
      visits += 1 if event.method_id == :discard_channel
    end

    trace.enable { queue.discard_channel(:missing) }
    expect(visits).to eq(0)

    trace.enable { channels.each { |channel| queue.discard_channel(channel) } }
    expect(visits).to eq(channels.size)
  end
end
