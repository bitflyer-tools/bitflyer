# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'weakref'
require_relative '../../support/blocked_stdout'
require_relative '../../support/callback_diagnostics'

RSpec.describe Bitflyer::Realtime::CallbackDispatcher do
  include BlockedStdout
  include CallbackDiagnostics

  subject(:dispatcher) do
    described_class.new(lock, &resolve_callback)
  end

  let(:lock) { Mutex.new }
  let(:transport) { instance_double(Bitflyer::Realtime::Transport, closed?: false) }
  let(:token) { Object.new }
  let(:received) { Queue.new }
  let(:resolve_callback) { ->(*) { ->(message) { received << message } } }
  let(:started) { Queue.new }
  let(:resume) { Queue.new }
  let(:notifications) do
    Bitflyer::Realtime::SubscriptionNotifications.new(dispatcher).tap do |notifier|
      notifier.subscription_failed = ->(channel, error) { received << [channel, error] }
    end
  end

  before do
    lock.synchronize { dispatcher.reset(transport) }
    dispatcher.enqueue_ready(transport) do
      started << true
      resume.pop
      received << :running
    end
    expect(started.pop(timeout: 5)).to be(true)
  end

  after do
    lock.synchronize { dispatcher.stop }
    resume.close
    wait_for_diagnostic
  end

  it 'allows observer delivery while a market data callback is blocked' do
    observers = Bitflyer::Realtime::ObserverDispatcher.new
    callback = lambda do |_message|
      started << true
      resume.pop
    end
    allow(resolve_callback).to receive(:call).and_return(callback)
    dispatcher.enqueue_callback(:ticker, token, 'blocked', transport)
    resume << true
    expect(started.pop(timeout: 5)).to be(true)

    observers.dispatch(transport, ->(payload) { received << payload }, :observed)
    expect(Array.new(2) { received.pop(timeout: 5) }).to eq(%i[running observed])
  ensure
    observers.discard(transport)
  end

  it 'delivers the next queued callback on the same worker when the diagnostic thread cannot start' do
    wait_for_diagnostic
    described_class.instance_variable_get(:@diagnostic_worker)&.kill&.join(5)
    allow(Thread).to receive(:new).and_call_original
    allow(Thread).to receive(:new).with(no_args).and_raise(ThreadError, 'cannot start diagnostic thread')

    dispatcher.enqueue_ready(transport) do
      started << Thread.current
      raise 'Sensitive callback details'
    end
    dispatcher.enqueue_ready(transport) { received << Thread.current }
    resume << true

    worker = started.pop(timeout: 5)
    expect(worker).to be_a(Thread)
    expect(received.pop(timeout: 5)).to eq(:running)
    expect(received.pop(timeout: 5)).to equal(worker)
    expect(Thread).to have_received(:new).with(no_args).once

    allow(Thread).to receive(:new).with(no_args).and_call_original
    expect do
      dispatcher.invoke_callback { raise 'Sensitive callback details' }
      wait_for_diagnostic
    end.to output("Realtime callback failed\n").to_stdout
  end

  it 'delivers the next queued callback when stdout is disconnected' do
    original_stdout = $stdout
    IO.pipe do |reader, writer|
      reader.close
      writer.sync = true
      $stdout = writer
      expect_next_callback_after_failure
    ensure
      $stdout = original_stdout
    end
  end

  it 'delivers the next queued callback when stdout is closed' do
    original_stdout = $stdout
    IO.pipe do |_reader, writer|
      writer.close
      $stdout = writer
      expect_next_callback_after_failure
    ensure
      $stdout = original_stdout
    end
  end

  it 'continues delivery and drops repeated diagnostics while stdout is blocked' do
    writes = Queue.new
    worker = nil

    with_blocked_stdout do
      writer = $stdout
      allow(writer).to receive(:puts).and_wrap_original do |puts, message|
        writes << Thread.current
        puts.call(message)
      end
      expect_next_callback_after_failure
      worker = writes.pop(timeout: 5)
      expect(worker).to be_a(Thread)

      100.times { dispatcher.enqueue_ready(transport) { raise 'Sensitive callback details' } }
      dispatcher.enqueue_ready(transport) { received << :done }

      expect(received.pop(timeout: 5)).to eq(:done)
      expect(worker).to be_alive
      expect(described_class.instance_variable_get(:@diagnostic_worker)).to equal(worker)
    end

    wait_for_diagnostic
    expect(writes).to be_empty
  end

  it 'delivers a pending disconnect when writing the callback diagnostic fails' do
    finish_disconnect = Queue.new
    failing_callback = lambda do |_error|
      Thread.current.report_on_exception = false
      started << true
      finish_disconnect.pop
      raise 'Sensitive callback details'
    end
    pending_error = RuntimeError.new('pending disconnect')
    original_stderr = $stderr

    IO.pipe do |reader, writer|
      reader.close
      writer.sync = true
      $stderr = writer
      lock.synchronize { dispatcher.dispatch_disconnected(nil, failing_callback) }
      expect(started.pop(timeout: 5)).to be(true)
      lock.synchronize { dispatcher.dispatch_disconnected(pending_error, ->(error) { received << error }) }
      finish_disconnect << true

      expect(received.pop(timeout: 5)).to equal(pending_error)
    ensure
      $stderr = original_stderr
    end
  ensure
    finish_disconnect.close
  end

  it 'delivers the latest pending disconnect after the callback exits without another disconnect' do
    release_disconnect = Queue.new
    exiting_callback = lambda do |_error|
      started << Thread.current
      release_disconnect.pop
      Thread.exit
    end
    lock.synchronize { dispatcher.dispatch_disconnected(:first, exiting_callback) }
    worker = started.pop(timeout: 5)
    expect(worker).to be_a(Thread)

    callback = ->(error) { received << [Thread.current, error] }
    lock.synchronize do
      dispatcher.dispatch_disconnected(:superseded, callback)
      dispatcher.dispatch_disconnected(:latest, callback)
    end
    expect(received).to be_empty

    release_disconnect.close
    expect(worker.join(5)).to equal(worker)
    successor, error = received.pop(timeout: 5)
    expect(error).to eq(:latest)
    expect(successor).to be_a(Thread)
    expect(successor).not_to equal(worker)
    expect(successor.join(5)).to equal(successor)
    expect(received).to be_empty
  ensure
    release_disconnect.close
  end

  it 'accounts for market data and failures independently and shares their delivery order with ready' do
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_QUEUE_LIMIT', 1)
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_PAYLOAD_LIMIT', 1)
    dispatcher.enqueue_callback(:ticker, token, 'discarded', transport)
    dispatcher.enqueue_failure(transport, :other, 0) { received << :failure }
    dispatcher.enqueue_failure(transport, :other, 0) { received << :dropped_failure }
    dispatcher.enqueue_callback(:ticker, token, 'dropped', transport)
    lock.synchronize { dispatcher.discard_channel_callbacks(:ticker) }
    dispatcher.enqueue_callback(:ticker, token, 'fresh', transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(4) { received.pop(timeout: 5) }).to eq([:running, :failure, 'fresh', :ready])
  end

  it 'reclaims count and bytes for interleaved events while preserving FIFO order' do
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_QUEUE_LIMIT', 4)
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', 4)
    dispatcher.enqueue_callback(:removed, token, 3, transport)
    dispatcher.enqueue_callback(:kept, token, 1, transport)
    dispatcher.enqueue_failure(transport, :other, 0) { received << :failure }
    dispatcher.enqueue_callback(:removed, token, 3, transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    dispatcher.enqueue_callback(:kept, token, 2, transport)
    lock.synchronize { dispatcher.discard_channel_callbacks(:removed) }
    dispatcher.enqueue_callback(:removed, token, 10, transport)
    dispatcher.enqueue_ready(transport) { received << :done }
    resume << true

    expect(Array.new(7) { received.pop(timeout: 5) }).to eq([:running, 1, :failure, :ready, 2, 10, :done])
  end

  it 'admits only recorder batches that fit the remaining byte budget' do
    json = '[{"price":100.2500,"size":1.230e-08}]'
    batch = JSON.parse(json, decimal_class: Bitflyer::Realtime::ExecutionDecimal)
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', (2 * json.bytesize) - 1)

    dispatcher.enqueue_callback(:executions, token, batch, transport)
    expect(dispatcher.take_callback_overflow).to be(false)
    dispatcher.enqueue_callback(:executions, token, batch, transport)
    expect(dispatcher.take_callback_overflow).to be(true)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, batch, :ready])
  end

  it 'stops sizing repeated oversized payloads before visiting their remaining values' do
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', 2_048)
    pending = 'a' * 1_024
    oversized = ["\n" * 900, 1.5]
    dispatcher.enqueue_callback(:ticker, token, pending, transport)

    allow(JSON).to receive(:generate).and_call_original
    10.times { dispatcher.enqueue_callback(:ticker, token, oversized, transport) }
    dispatcher.enqueue_callback(:ticker, token, 10**1_024, transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(JSON).not_to have_received(:generate)
    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, pending, :ready])
  end

  it 'reclaims failure count and bytes on cancellation while preserving notification order' do
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 3)
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_PAYLOAD_LIMIT', 4)
    notifications.failure(transport, :first, 1)
    notifications.failure(transport, :removed, 10)
    dispatcher.enqueue_ready(transport) { received << :ready }
    notifications.failure(transport, :second, 2)
    lock.synchronize { dispatcher.discard_channel_callbacks(:removed) }
    notifications.failure(transport, :removed, 20)
    resume << true

    expect(Array.new(5) { received.pop(timeout: 5) }).to eq(
      [:running, [:first, 1], :ready, [:second, 2], [:removed, 20]]
    )
  end

  it 'drops repeated failures over the remaining byte budget and admits exact fits in FIFO order' do
    first = { 'message' => "日本語\n" }
    second = "\x00\t"
    budget = [first, second].sum { |error| JSON.generate(error, allow_nan: true).bytesize }
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_PAYLOAD_LIMIT', budget)
    notifications.failure(transport, :first, first)

    allow(JSON).to receive(:generate).and_call_original
    10.times { notifications.failure(transport, :oversized, ["\n" * budget, 1.5]) }
    notifications.failure(transport, :over_escaped_budget, ["\n" * 5, 1.5])
    notifications.failure(transport, :second, second)
    notifications.failure(transport, :over_budget, 0)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(JSON).not_to have_received(:generate)
    expect(Array.new(4) { received.pop(timeout: 5) }).to eq([:running, [:first, first], [:second, second], :ready])
  end

  it 'skips measuring failures when the failure queue reaches its count limit' do
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 1)
    notifications.failure(transport, :first, 'queued')
    sizer = Bitflyer::Realtime.const_get(:CallbackPayloadSize)
    allow(sizer).to receive(:measure).and_call_original

    notifications.failure(transport, :dropped, 'extra')
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(sizer).not_to have_received(:measure)
    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, [:first, 'queued'], :ready])
  end

  it 'rechecks the failure byte budget after sizing' do
    stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_PAYLOAD_LIMIT', 3)
    allow(JSON).to receive(:generate).with(1.5, allow_nan: true) do
      notifications.failure(transport, :first, 'x')
      '1.5'
    end

    notifications.failure(transport, :dropped, 1.5)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, [:first, 'x'], :ready])
  end

  it 'measures each value once as the available byte budget grows' do
    payload = [1.5, 2.5, 3.5]
    expected = JSON.generate(payload, allow_nan: true).bytesize
    budgets = [5, 6, 7, 10, expected].each
    allow(JSON).to receive(:generate).and_call_original

    size = dispatcher.send(:measure_callback_payload, payload) { budgets.next }

    expect(size).to eq(expected)
    payload.each do |value|
      expect(JSON).to have_received(:generate).with(value, allow_nan: true).once
    end
  end

  it 'admits exactly the compact JSON byte budget in delivery order' do
    first = { "é\"\x01" => ["/\\\b\t\n\f\r", '日本語🙂', 1, 1.5, true, false, nil, [], {}] }
    second = { '' => ["\x00\u001f\u2028\u2029", (10**100) - 1, -(10**100)] }
    budget = [first, second].sum { |payload| JSON.generate(payload, allow_nan: true).bytesize }
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', budget)
    dispatcher.enqueue_callback(:ticker, token, first, transport)
    dispatcher.enqueue_callback(:ticker, token, second, transport)
    dispatcher.enqueue_callback(:ticker, token, 0, transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(4) { received.pop(timeout: 5) }).to eq([:running, first, second, :ready])
  end

  it 'rechecks the byte budget when another event fills the queue during sizing' do
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', 3)
    allow(JSON).to receive(:generate).with(1.5, allow_nan: true) do
      dispatcher.enqueue_callback(:ticker, token, 'x', transport)
      '1.5'
    end
    dispatcher.enqueue_callback(:ticker, token, 1.5, transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, 'x', :ready])
  end

  it 'retries sizing when queued work is discarded during an over-budget measurement' do
    stub_const('Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT', 10)
    dispatcher.enqueue_callback(:other, token, 'abc', transport)
    payload = [1.5, 'x']
    allow(JSON).to receive(:generate).with(1.5, allow_nan: true) do
      lock.synchronize { dispatcher.discard_channel_callbacks(:other) }
      '1.5'
    end
    dispatcher.enqueue_callback(:ticker, token, payload, transport)
    dispatcher.enqueue_ready(transport) { received << :ready }
    resume << true

    expect(Array.new(3) { received.pop(timeout: 5) }).to eq([:running, payload, :ready])
  end

  it 'discards queued work from the previous transport while its running callback finishes' do
    replacement = instance_double(Bitflyer::Realtime::Transport, closed?: false)
    dispatcher.enqueue_callback(:ticker, token, 'stale', transport)
    dispatcher.enqueue_failure(transport, :other, 'stale') { received << :stale_failure }
    lock.synchronize { dispatcher.reset(replacement) }
    dispatcher.enqueue_callback(:ticker, token, 'late', transport)
    dispatcher.enqueue_callback(:ticker, token, 'fresh', replacement)
    resume << true

    expect(Array.new(2) { received.pop(timeout: 5) }).to eq([:running, 'fresh'])
  end

  context 'when the callback worker is idle' do
    let(:resolve_callback) { ->(*) { ->(_message) { started << Thread.current } } }

    def enqueue_tracked_callback
      socket = Struct.new(:closed?).new(false)
      message = [{ 'price' => 100, 'size' => 1 }]
      lock.synchronize { dispatcher.reset(socket) }
      dispatcher.enqueue_callback(:ticker, token, message, socket)
      [WeakRef.new(message), WeakRef.new(socket)]
    end

    it 'releases the completed payload and lets reset release the previous transport' do
      # Let the producer thread exit so its stack cannot keep the tracked objects alive.
      payload, socket = Thread.new { enqueue_tracked_callback }.value
      resume << true
      worker = started.pop(timeout: 5)
      expect(worker).to be_a(Thread)
      Timeout.timeout(5) { Thread.pass while worker.status == 'run' }
      expect(worker.status).to eq('sleep')

      GC.start
      expect(payload.weakref_alive?).to be_falsey
      lock.synchronize { dispatcher.reset }
      GC.start
      expect(socket.weakref_alive?).to be_falsey
      expect(worker).to be_alive
    end
  end

  describe 'worker exit during a subscription callback' do
    let(:resolve_callback) do
      lambda do |channel, *|
        next ->(message) { received << message } unless channel == :exiting

        lambda do |_message|
          started << Thread.current
          resume.pop
          Thread.exit
        end
      end
    end

    def start_exiting_callback
      dispatcher.enqueue_callback(:exiting, token, 'exit', transport)
      resume << true
      worker = started.pop(timeout: 5)
      expect(worker).to be_a(Thread)
      expect(received.pop(timeout: 5)).to eq(:running)
      worker
    end

    it 'drains pending callbacks in order without another enqueue' do
      worker = start_exiting_callback
      dispatcher.enqueue_callback(:ticker, token, 'pending', transport)
      dispatcher.enqueue_ready(transport) { received << :ready }
      dispatcher.enqueue_callback(:ticker, token, 'last', transport)
      expect(received).to be_empty
      resume << true

      expect(worker.join(5)).to eq(worker)
      expect(Array.new(3) { received.pop(timeout: 5) }).to eq(['pending', :ready, 'last'])
    end

    it 'delivers callbacks enqueued after the worker finishes with an empty queue' do
      worker = start_exiting_callback
      resume << true
      expect(worker.join(5)).to eq(worker)

      dispatcher.enqueue_callback(:ticker, token, 'later', transport)
      expect(received.pop(timeout: 5)).to eq('later')
    end

    it 'discards pending callbacks and rejects later callbacks after shutdown' do
      worker = start_exiting_callback
      dispatcher.enqueue_callback(:ticker, token, 'pending', transport)
      lock.synchronize { dispatcher.stop }
      resume << true
      expect(worker.join(5)).to eq(worker)

      dispatcher.enqueue_callback(:ticker, token, 'later', transport)
      expect(dispatcher.instance_variable_get(:@callback_worker).instance_variable_get(:@thread)).to be_nil
      expect(received).to be_empty
    end
  end

  def expect_next_callback_after_failure
    dispatcher.enqueue_ready(transport) { raise 'Sensitive callback details' }
    dispatcher.enqueue_callback(:ticker, token, 'next', transport)
    resume << true

    expect(Array.new(2) { received.pop(timeout: 5) }).to eq([:running, 'next'])
  end
end

RSpec.describe Bitflyer::Realtime::CallbackDispatcher, '#invoke_callback' do
  include CallbackDiagnostics

  it 'reuses the same writer across completed diagnostics and captures stdout for each failure' do
    dispatcher = described_class.new(Mutex.new) { nil }
    writers = Array.new(3) do
      expect do
        dispatcher.invoke_callback { raise 'Sensitive callback details' }
        wait_for_diagnostic
      end.to output("Realtime callback failed\n").to_stdout
      described_class.instance_variable_get(:@diagnostic_worker)
    end
    expect(writers.first).to be_alive
    expect(writers.uniq.size).to eq(1)
  end
end
