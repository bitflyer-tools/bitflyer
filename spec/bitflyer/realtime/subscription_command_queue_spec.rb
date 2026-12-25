# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::SubscriptionCommandQueue do
  subject(:queue) { described_class.new }

  let(:socket) { instance_double(Bitflyer::Realtime::Transport) }
  let(:capacity_error) { Bitflyer::Realtime::SubscriptionCapacityError }

  before { stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2) }

  it 'removes a subscription before dispatch without scheduling an unsubscribe' do
    queue.subscribe([:ticker], socket, pending_count: 0) { 0 }
    queue.cancel([0], [], socket) { raise 'unexpected writer startup' }

    expect(queue).to be_empty
    expect(queue.shift).to be_nil
  end

  it 'reuses a canceled slot at capacity and dispatches surviving commands in FIFO order' do
    queue.subscribe(%i[snapshot other], socket, pending_count: 0) { |channel| channel == :snapshot ? 0 : 1 }
    queue.cancel([0], [:delta], socket)

    expect(queue.shift).to eq([socket, [:subscribe, :other, 1], 1])
    expect(queue.shift).to eq([socket, [:unsubscribe, :delta, nil], nil])
    expect(queue).to be_empty
  end

  it 'does not count duplicate or dispatched IDs as additional free slots' do
    queue.subscribe(%i[first second], socket, pending_count: 0) { |channel| channel == :first ? 0 : 1 }
    queue.shift
    queue.cancel([], [:active], socket)

    expect { queue.cancel([0, 1, 1], %i[one two], socket) { raise 'unexpected writer startup' } }
      .to raise_error(capacity_error)
    expect(queue.shift).to eq([socket, [:subscribe, :second, 1], 1])
    expect(queue.shift).to eq([socket, [:unsubscribe, :active, nil], nil])
    expect(queue).to be_empty
  end

  it 'rejects an oversized subscription batch before allocating request IDs' do
    queue.cancel([], [:active], socket)

    expect { queue.subscribe(%i[first second], socket, pending_count: 0) { raise 'unexpected request' } }
      .to raise_error(capacity_error)
    expect(queue.shift).to eq([socket, [:unsubscribe, :active, nil], nil])
    expect(queue).to be_empty
  end

  it 'allows cancellations that reduce an oversized setup queue' do
    queue.replay(%i[first second third], socket) { |channel| %i[first second third].index(channel) }
    queue.cancel([0], [], socket)

    expect(queue.shift).to eq([socket, [:subscribe, :second, 1], 1])
    expect(queue.shift).to eq([socket, [:subscribe, :third, 2], 2])
  end
end
