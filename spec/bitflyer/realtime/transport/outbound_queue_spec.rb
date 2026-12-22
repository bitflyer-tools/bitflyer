# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Bitflyer::Realtime::Transport::OutboundQueue do
  subject(:queue) { described_class.new }

  before do
    stub_const('Bitflyer::Realtime::Transport::MAX_OUTBOUND_FRAMES', 2)
    stub_const('Bitflyer::Realtime::Transport::MAX_OUTBOUND_BYTES', 4)
  end

  it 'rejects a third frame even when bytes remain' do
    2.times { queue.publish('x', nil, nil) }

    expect { queue.publish('x', nil, nil) }.to raise_error(IOError) do |error|
      expect(queue.overflow).to equal(error)
    end
  end

  it 'limits the combined byte size of multibyte frames' do
    expect(queue.publish('é', nil, nil)).to eq(2)
    expect { queue.publish('abc', nil, nil) }.to raise_error(IOError, 'WebSocket outbound queue limit exceeded')
  end

  it 'restores frame and byte capacity in FIFO order and preserves callbacks' do
    guard = -> { true }
    completion = -> {}
    queue.publish('abc', guard, completion)
    queue.publish('d', nil, nil)

    expect(queue.take).to eq(['abc', guard, completion])
    expect(queue.publish('efg', nil, nil)).to eq(3)
    expect(queue.take).to eq(['d', nil, nil])
    expect(queue.take).to eq(['efg', nil, nil])
    expect(queue.take).to be_nil
  end

  it 'offers automatic replies before the deferred close event' do
    queue.publish('pong', nil, nil)
    queue.defer_close(:close, 1000)

    expect(queue).to be_closing
    expect(queue.wait_for_work).to eq(:frames)
    expect(queue.take).to eq(['pong', nil, nil])
    expect(queue.wait_for_work).to eq([:close, 1000])
  end

  it 'discards pending work and rejects new frames on shutdown' do
    queue.publish('x', nil, nil)
    queue.defer_close(:close, nil)
    queue.stop

    expect(queue.take).to be_nil
    expect(queue.wait_for_work).to be_nil
    expect { queue.publish('y', nil, nil) }.to raise_error(IOError, 'WebSocket is closed')
  end

  it 'wakes an idle writer when the driver publishes a reply' do
    expect(wake_writer { queue.publish('pong', nil, nil) }).to eq(:frames)
  end

  it 'wakes an idle writer for a deferred error without a reply' do
    error = IOError.new
    expect(wake_writer { queue.defer_close(:error, error) }).to eq([:error, error])
  end

  it 'wakes an idle writer on shutdown' do
    expect(wake_writer { queue.stop }).to be_nil
  end

  def wake_writer
    writer = Thread.new { queue.wait_for_work }
    Timeout.timeout(2) { Thread.pass until writer.status == 'sleep' }
    yield
    expect(writer.join(2)).to equal(writer)
    writer.value
  ensure
    writer&.kill
  end
end
