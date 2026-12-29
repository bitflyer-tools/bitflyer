# frozen_string_literal: true

require 'spec_helper'
require 'bitflyer/execution_output_queue'

describe Bitflyer::ExecutionOutputQueue do
  subject(:queue) { described_class.new(max_batches: 2, max_bytes: 6) }

  it 'releases the full byte budget as soon as the writer takes a batch' do
    taken = Queue.new
    resume = Queue.new
    expect(queue.push(%w[abc def])).to be(true)
    writer = Thread.new do
      taken << queue.pop
      resume.pop
    end

    expect(taken.pop(timeout: 2)).to eq(%w[abc def])
    expect(queue.push(['123456'])).to be(true)
  ensure
    queue.close
    resume.close
    writer&.join
  end

  it 'rejects a whole batch over the byte limit and preserves the remaining capacity' do
    expect(queue.push(['雪'])).to be(true)
    expect(queue.push(%w[ab cd])).to be(false)
    expect(queue.push(['abc'])).to be(true)

    queue.close
    expect(queue.pop).to eq(['雪'])
    expect(queue.pop).to eq(['abc'])
    expect(queue.pop).to be_nil
  end

  it 'reuses a batch slot in FIFO order while counting bytes still queued' do
    expect(queue.push(['a'])).to be(true)
    expect(queue.push(['bbb'])).to be(true)
    expect(queue.push(['c'])).to be(false)
    expect(queue.pop).to eq(['a'])
    expect(queue.push(['dddd'])).to be(false)
    expect(queue.push(['d'])).to be(true)

    queue.close
    expect(queue.pop).to eq(['bbb'])
    expect(queue.pop).to eq(['d'])
    expect(queue.pop).to be_nil
    expect(queue.push(['e'])).to be(false)
  end
end
