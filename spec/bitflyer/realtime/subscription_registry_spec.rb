# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::SubscriptionRegistry do
  subject(:registry) do
    described_class.new do |socket, command, before_write|
      commands << [socket, command] if !before_write || before_write.call
    end
  end

  let(:commands) { [] }

  let(:transport) { instance_double(Bitflyer::Realtime::Transport) }

  def drain(registry)
    writer = registry.lock.synchronize { registry.flush_in_background { |error| raise error } }
    expect(writer.join(5)).to eq(writer) if writer
  end

  before do
    @now = 100_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @now }
  end

  it 'keeps a token through callback replacement and session reset, and revokes it on unsubscribe' do
    first = ->(_message) {}
    second = ->(_message) {}
    registry.lock.synchronize do
      registry.register(:ticker, first)
      token = registry.token(:ticker)
      snapshot = registry.callbacks
      registry.register(:ticker, second)
      registry.reset

      expect(snapshot).to be_frozen
      expect(snapshot[:ticker]).to equal(first)
      expect(registry.callback(:ticker, token)).to equal(second)
      expect(registry.unregister?(:ticker)).to be(true)
      registry.register(:ticker, first)
      expect(registry.callback(:ticker, token)).to be_nil
    end
  end

  it 'ignores a queued acknowledgment and expires setup at the deadline' do
    registry.lock.synchronize do
      registry.setup([:ticker], transport)
      expect(registry.acknowledge(0) { [nil] }).to be_nil
    end
    drain(registry)

    @now += 10_000
    registry.lock.synchronize do
      expect(registry.acknowledge(0) { [nil] }).to eq(:expired)
      expect(registry).not_to be_setup_acknowledged
      expect(registry).not_to be_setup_recovered
      expect(registry).not_to be_acknowledged(:ticker)
      expect(registry.acknowledge(0) { [nil] }).to be_nil
    end
  end

  describe 'a setup frame waiting for the transport writer' do
    subject(:registry) do
      described_class.new do |_, command, before_write|
        writes << -> { commands << command if !before_write || before_write.call }
      end
    end

    let(:writes) { [] }

    before do
      registry.lock.synchronize { registry.setup([:ticker], transport) }
      drain(registry)
    end

    it 'accepts acknowledgments only after the write starts' do
      expect(registry).not_to be_awaiting_acknowledgment(:ticker)
      expect(registry.subscription_state(:ticker)).to eq(:queued)
      expect(registry.acknowledge(0) { [nil] }).to be_nil
      expect(registry).not_to be_setup_acknowledged

      writes.first.call
      expect(registry).to be_awaiting_acknowledgment(:ticker)
      expect(registry.subscription_state(:ticker)).to eq(:started)
      expect(registry.acknowledge(0) { [nil] }).to eq([:ticker, nil])
      expect(registry.subscription_state(:ticker)).to eq(:acknowledged)
      expect(registry).to be_setup_acknowledged
    end

    it 'skips both frames when canceled before the write' do
      registry.cancel_subscriptions([:ticker], transport)
      drain(registry)
      writes.each(&:call)
      expect(commands).to be_empty
    end

    it 'rejects a stale write after the replacement session reuses the id' do
      registry.reset
      registry.setup([:ticker], transport)
      writes.first.call
      expect(commands).to be_empty
      expect(registry).not_to be_awaiting_acknowledgment(:ticker)
    end

    it 'counts time waiting for the writer toward the shared setup deadline' do
      @now += 9_999
      writes.first.call
      @now += 1
      expect(registry.expire_runtime_subscriptions).to be_empty
      expect(registry.acknowledge(0) { [nil] }).to eq(:expired)
    end
  end

  it 'records a successful acknowledgment and queues cancellation of an active subscription' do
    registry.lock.synchronize { registry.setup([:ticker], transport) }
    drain(registry)

    registry.lock.synchronize do
      expect(registry.acknowledge(0) { [nil] }).to eq([:ticker, nil])
      expect(registry).to be_acknowledged(:ticker)
      expect(registry).to be_setup_acknowledged
      registry.cancel_subscriptions([:ticker], transport)
      expect(registry).not_to be_acknowledged(:ticker)
    end

    drain(registry)
    expect(commands).to eq([[transport, [:subscribe, :ticker, 0]], [transport, [:unsubscribe, :ticker, nil]]])
  end

  it 'waits for every rejected setup channel to recover or be canceled' do
    registry.lock.synchronize { registry.setup(%i[ticker executions], transport) }
    drain(registry)

    registry.lock.synchronize do
      registry.acknowledge(0) { ['rejected'] }
      registry.acknowledge(1) { ['rejected'] }
      registry.queue_subscriptions(%i[ticker unrelated], transport)
    end
    drain(registry)

    registry.lock.synchronize do
      registry.acknowledge(3) { [nil] }
      expect(registry).not_to be_setup_recovered
      registry.acknowledge(2) { [nil] }
      expect(registry).not_to be_setup_recovered
      registry.cancel_subscriptions([:executions], transport)
      expect(registry).to be_setup_recovered
      expect(registry).not_to be_setup_acknowledged
    end
  end

  describe 'session replacement with a blocked writer' do
    subject(:registry) do
      described_class.new do |socket, command|
        if socket.equal?(transport)
          started << command
          resume.pop
        else
          commands << [socket, command]
        end
      end
    end

    let(:started) { Queue.new }
    let(:resume) { Queue.new }
    let(:errors) { Queue.new }
    let(:replacement) { instance_double(Bitflyer::Realtime::Transport) }

    def start_writer
      registry.lock.synchronize do
        registry.queue_subscriptions(%i[first second], transport)
        registry.flush_in_background { |error| errors << error }
      end
    end

    it 'replays on the replacement while the old session writer is still blocked' do
      stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2)
      old_writer = start_writer
      expect(started.pop(timeout: 5)).to eq([:subscribe, :first, 0])

      registry.lock.synchronize do
        expect { registry.queue_subscription(:excess, transport) }
          .to raise_error(Bitflyer::Realtime::SubscriptionCapacityError)
        registry.reset
        expect(registry).not_to be_pending(:first)
        expect(registry).not_to be_pending(:second)
        registry.setup(%i[first second], replacement)
      end
      drain(registry)
      expect(commands).to eq([[replacement, [:subscribe, :first, 0]], [replacement, [:subscribe, :second, 1]]])
      resume.close
      expect(old_writer.join(5)).to eq(old_writer)
      expect(started).to be_empty
      expect(errors).to be_empty
    ensure
      resume.close
      old_writer&.join(5)
    end
  end

  it 'starts the deadline at write authorization and skips canceled requests' do
    registry.lock.synchronize do
      registry.setup([], transport)
      registry.queue_subscription(:canceled, transport)
      registry.cancel_subscriptions([:canceled], transport)
      registry.queue_subscription(:ticker, transport)
      @now += 20_000
      expect(registry.expire_runtime_subscriptions).to be_empty
    end
    drain(registry)

    expect(commands).to eq([[transport, [:subscribe, :ticker, 1]]])

    registry.lock.synchronize do
      @now += 9_999
      expect(registry.expire_runtime_subscriptions).to be_empty
      @now += 1
      expect(registry.expire_runtime_subscriptions).to eq([[:ticker, described_class::RUNTIME_TIMEOUT_ERROR]])
      expect(registry.acknowledge(1) { [nil] }).to be_nil
      expect(registry).to be_setup_acknowledged
      registry.queue_subscription(:ticker, transport)
      registry.cancel_subscriptions([:ticker], transport)
    end

    drain(registry)
    expect(commands.last).to eq([transport, [:unsubscribe, :ticker, nil]])
    expect(commands.size).to eq(2)
  end

  it 'rejects an oversized cancellation without changing acknowledged, pending, or queued subscriptions' do
    stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2)
    registry.lock.synchronize { registry.setup(%i[first second pending], transport) }
    drain(registry)
    commands.clear

    registry.lock.synchronize do
      registry.acknowledge(0) { [nil] }
      registry.acknowledge(1) { [nil] }
      registry.queue_subscription(:queued, transport)
      expect { registry.cancel_subscriptions(%i[first second pending queued queued], transport) }
        .to raise_error(Bitflyer::Realtime::SubscriptionCapacityError)

      expect(registry).to be_acknowledged(:first)
      expect(registry).to be_acknowledged(:second)
      expect(registry.acknowledge(2) { [nil] }).to eq([:pending, nil])
      expect(registry).to be_pending(:queued)
    end

    drain(registry)
    expect(commands).to eq([[transport, [:subscribe, :queued, 3]]])
  end

  it 'uses slots freed in the same cancellation batch for unsubscribe commands' do
    stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2)
    registry.lock.synchronize { registry.setup([:active], transport) }
    drain(registry)
    commands.clear

    registry.lock.synchronize do
      registry.acknowledge(0) { [nil] }
      registry.queue_subscriptions(%i[retained canceled], transport)
      registry.cancel_subscriptions(%i[active canceled], transport)
      expect(registry).not_to be_pending(:canceled)
      expect(registry).not_to be_acknowledged(:active)
    end

    drain(registry)
    expect(commands).to eq([[transport, [:subscribe, :retained, 1]], [transport, [:unsubscribe, :active, nil]]])
  end

  it 'removes queued subscriptions immediately and dispatches surviving frames in FIFO order' do
    registry.lock.synchronize { registry.setup(%i[active other_active], transport) }
    drain(registry)
    commands.clear

    registry.lock.synchronize do
      registry.acknowledge(0) { [nil] }
      registry.acknowledge(1) { [nil] }
      registry.queue_subscription(:first, transport)
      registry.queue_subscription(:canceled, transport)
      registry.cancel_subscriptions([:active], transport)
      registry.queue_subscription(:last, transport)
      registry.cancel_subscriptions([:other_active], transport)
      registry.cancel_subscriptions([:canceled], transport)
    end

    drain(registry)

    expected = [
      [transport, [:subscribe, :first, 2]],
      [transport, [:unsubscribe, :active, nil]],
      [transport, [:subscribe, :last, 4]],
      [transport, [:unsubscribe, :other_active, nil]]
    ]
    expect(commands).to eq(expected)
  end

  it 'keeps setup and queued runtime subscriptions out of runtime expiry' do
    registry.lock.synchronize { registry.setup(%i[setup_first setup_second], transport) }
    drain(registry)

    registry.lock.synchronize do
      registry.queue_subscription(:unsent, transport)
      @now += 10_000
      expect(registry.expire_runtime_subscriptions).to be_empty
      expect(registry.expire_setup_subscriptions).to be(true)
    end
  end

  it 'removes runtime deadlines after responses, cancellation, and timeout' do
    registry.lock.synchronize do
      registry.queue_subscriptions(%i[accepted rejected canceled polled late], transport)
    end
    drain(registry)

    registry.lock.synchronize do
      expect(registry.acknowledge(0) { [nil] }).to eq([:accepted, nil])
      expect(registry.acknowledge(1) { ['Rejected'] }).to eq([:rejected, 'Rejected'])
      registry.cancel_subscriptions([:canceled], transport)

      @now += 10_000
      error = described_class::RUNTIME_TIMEOUT_ERROR
      expect(registry.acknowledge(4) { raise 'Decoded an expired acknowledgment' }).to eq([:late, error])
      expect(registry.expire_runtime_subscriptions).to eq([[:polled, error]])
      expect(registry.expire_runtime_subscriptions).to be_empty
      expect(registry).to be_acknowledged(:accepted)
      registry.cancel_subscriptions(%i[late polled], transport)
    end
    drain(registry)
    expected = [
      [transport, [:unsubscribe, :late, nil]],
      [transport, [:unsubscribe, :polled, nil]]
    ]
    expect(commands.last(2)).to eq(expected)
  end

  it 'clears started runtime deadlines when the setup deadline invalidates pending subscriptions' do
    registry.lock.synchronize { registry.setup([:setup], transport) }
    @now += 1
    registry.lock.synchronize { registry.queue_subscription(:runtime, transport) }
    drain(registry)

    registry.lock.synchronize do
      @now += 9_999
      expect(registry.expire_setup_subscriptions).to be(true)
      @now += 1
      expect(registry.expire_runtime_subscriptions).to be_empty
    end
  end

  it 'clears started runtime deadlines on session reset' do
    registry.lock.synchronize { registry.queue_subscription(:ticker, transport) }
    drain(registry)

    registry.lock.synchronize do
      registry.reset
      registry.queue_subscription(:ticker, transport)
      @now += 10_000
      expect(registry.expire_runtime_subscriptions).to be_empty
      expect(registry).to be_pending(:ticker)
    end
  end
end
