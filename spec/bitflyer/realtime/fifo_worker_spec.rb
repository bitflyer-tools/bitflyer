# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe Bitflyer::Realtime.const_get(:FifoWorker) do
  subject(:worker) { described_class.new(lock, pending, stopping: -> { @stopping }, &:call) }

  let(:lock) { Mutex.new }
  let(:pending) { [] }
  let(:received) { Queue.new }
  let(:release) { Queue.new }

  after do
    lock.synchronize do
      @stopping = true
      worker.wake
    end
    release.close
  end

  def enqueue(&delivery)
    lock.synchronize { worker.enqueue { pending << delivery } }
  end

  it 'delivers one entry at a time in FIFO order outside the queue lock' do
    enqueue do
      received << lock.owned?
      release.pop
      received << :first
    end
    expect(received.pop(timeout: 5)).to be(false)
    enqueue { received << :second }
    enqueue { received << :third }
    expect(received).to be_empty

    release.close
    expect(Array.new(3) { received.pop(timeout: 5) }).to eq(%i[first second third])
  end

  it 'skips the entry when startup fails and retries on the next enqueue' do
    allow(Thread).to receive(:new).and_raise(ThreadError)
    expect(enqueue { received << :dropped }).to eq(:startup_failed)
    expect(pending).to be_empty

    allow(Thread).to receive(:new).and_call_original
    expect(enqueue { received << :next }).to eq(:enqueued)
    expect(received.pop(timeout: 5)).to eq(:next)
  end

  it 'wakes the same idle thread for the next entry' do
    enqueue { received << Thread.current }
    thread = received.pop(timeout: 5)
    expect(thread).to be_a(Thread)
    Timeout.timeout(5) { Thread.pass while thread.status == 'run' }
    expect(thread.status).to eq('sleep')

    enqueue { received << Thread.current }
    expect(received.pop(timeout: 5)).to equal(thread)
  end

  it 'restarts for pending entries after Thread.exit without another enqueue' do
    enqueue do
      received << Thread.current
      release.pop
      Thread.exit
    end
    exiting = received.pop(timeout: 5)
    expect(exiting).to be_a(Thread)
    enqueue { received << Thread.current }
    release.close

    expect(exiting.join(5)).to equal(exiting)
    replacement = received.pop(timeout: 5)
    expect(replacement).to be_a(Thread)
    expect(replacement).not_to equal(exiting)
  end
end
