# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Bitflyer::Realtime::ObserverDispatcher do
  subject(:dispatcher) { described_class.new }

  let(:transport) { instance_double(Bitflyer::Realtime::Transport) }
  let(:started) { Queue.new }
  let(:release) { Queue.new }
  let(:received) { Queue.new }

  after do
    release.close
    dispatcher.discard(transport)
  end

  it 'drops the failed notification and delivers the next one when enqueue raises ThreadError' do
    observer = ->(payload) { received << payload }
    worker = dispatcher.instance_variable_get(:@worker)
    allow(worker).to receive(:enqueue).and_raise(ThreadError)

    expect { dispatcher.dispatch(transport, observer, :dropped) }.not_to raise_error

    allow(worker).to receive(:enqueue).and_call_original
    dispatcher.dispatch(transport, observer, :next)
    expect(received.pop(timeout: 5)).to eq(:next)
  end

  it 'reuses the idle worker between notifications and releases it on discard' do
    observer = ->(_payload) { received << Thread.current }
    dispatcher.dispatch(transport, observer, :first)
    worker = received.pop(timeout: 5)
    expect(worker).to be_a(Thread)
    wait_until_idle(worker)

    dispatcher.dispatch(transport, observer, :second)
    expect(received.pop(timeout: 5)).to equal(worker)
    wait_until_idle(worker)

    dispatcher.discard(transport)
    expect(worker.join(5)).to equal(worker)
  end

  it 'preserves queued notifications in order when another transport is discarded' do
    closed = instance_double(Bitflyer::Realtime::Transport)
    blocking_observer = lambda do |_payload|
      started << Thread.current
      release.pop
    end
    dispatcher.dispatch(closed, blocking_observer, nil)
    worker = started.pop(timeout: 5)
    expect(worker).to be_a(Thread)

    observer = ->(payload) { received << payload }
    dispatcher.dispatch(transport, observer, :first)
    dispatcher.dispatch(closed, observer, :stale)
    dispatcher.dispatch(transport, observer, :second)
    dispatcher.discard(closed)

    release.close
    expect(received.pop(timeout: 5)).to eq(:first)
    expect(received.pop(timeout: 5)).to eq(:second)
    wait_until_idle(worker)
    expect(received).to be_empty
    dispatcher.discard(transport)
    expect(worker.join(5)).to equal(worker)
  end

  it 'drains a full queue in order after an observer exits without another dispatch' do
    exiting_observer = lambda do |_payload|
      started << Thread.current
      release.pop
      Thread.exit
    end
    dispatcher.dispatch(transport, exiting_observer, nil)
    worker = started.pop(timeout: 5)
    expect(worker).to be_a(Thread)

    observer = ->(payload) { received << [Thread.current, payload] }
    pending = Array.new(described_class::MAX_PENDING) { |index| index }
    (pending + [:overflow]).each { |payload| dispatcher.dispatch(transport, observer, payload) }
    expect(received).to be_empty

    release.close
    expect(worker.join(5)).to equal(worker)
    replacement, payload = received.pop(timeout: 5)
    expect(payload).to eq(pending.first)
    expect(replacement).to be_a(Thread)
    expect(replacement).not_to equal(worker)
    pending.drop(1).each do |expected|
      expect(received.pop(timeout: 5)).to eq([replacement, expected])
    end
    wait_until_idle(replacement)
    dispatcher.discard(transport)
    expect(replacement.join(5)).to equal(replacement)
    expect(received).to be_empty
  end

  def wait_until_idle(worker)
    Timeout.timeout(5) { Thread.pass while worker.status == 'run' }
    expect(worker.status).to eq('sleep')
  end
end
