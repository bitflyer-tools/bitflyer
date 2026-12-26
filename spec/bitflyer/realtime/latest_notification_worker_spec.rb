# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::LatestNotificationWorker do
  subject(:worker) { described_class.new }

  let(:started) { Queue.new }
  let(:release) { Queue.new }
  let(:delivered) { Queue.new }

  after { release.close }

  def block_first_notification
    worker.dispatch do
      started << Thread.current
      release.pop
      yield
    end
    started.pop(timeout: 5).tap { |thread| expect(thread).to be_a(Thread) }
  end

  def expect_serial_delivery
    thread = block_first_notification { delivered << :first }
    worker.dispatch { delivered << :superseded }
    worker.dispatch { delivered << [:latest, Thread.current] }
    expect(delivered).to be_empty

    release.close
    expect(thread.join(5)).to equal(thread)
    expect(Array.new(delivered.size) { delivered.pop(true) }).to eq([:first, [:latest, thread]])
  end

  it 'delivers only the latest pending notification serially and retires when idle' do
    expect_serial_delivery
    worker.dispatch { delivered << :later }
    expect(delivered.pop(timeout: 5)).to eq(:later)
  end

  it 'starts a successor for the latest pending notification when a callback exits the thread' do
    thread = block_first_notification { Thread.exit }
    worker.dispatch { delivered << :superseded }
    worker.dispatch { delivered << Thread.current }
    expect(delivered).to be_empty

    release.close
    expect(thread.join(5)).to equal(thread)
    successor = delivered.pop(timeout: 5)
    expect(successor).to be_a(Thread)
    expect(successor).not_to equal(thread)
    expect(successor.join(5)).to equal(successor)
    expect(delivered).to be_empty
  end

  it 'recovers serial delivery after a successor fails to start' do
    exiting = block_first_notification { Thread.exit }
    worker.dispatch { delivered << :dropped }
    expect(Thread).to receive(:new).ordered.and_raise(ThreadError)
    expect(Thread).to receive(:new).ordered.and_call_original

    release << true
    expect(exiting.join(5)).to equal(exiting)
    expect_serial_delivery
  end
end
