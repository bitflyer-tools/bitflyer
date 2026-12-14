# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::ObserverDispatcher do
  subject(:dispatcher) { described_class.new }

  let(:transport) { instance_double(Bitflyer::Realtime::Transport) }
  let(:started) { Queue.new }
  let(:release) { Queue.new }
  let(:received) { Queue.new }

  after { release.close }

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
    expect(replacement.join(5)).to equal(replacement)
    expect(received).to be_empty
  end
end
