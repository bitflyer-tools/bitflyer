# frozen_string_literal: true

require 'spec_helper'

describe Bitflyer::Realtime::DebugLogger do
  it 'drops new messages when the pending queue fills and resumes delivery when space is available' do
    stub_const('Bitflyer::Realtime::DebugLogger::MAX_PENDING', 1)
    logger = described_class.new
    written = Queue.new
    release = Queue.new
    allow(logger).to receive(:write) do |message|
      written << [message]
      release.pop if message == :blocked
    end

    logger.enqueue(:blocked)
    expect(written.pop(timeout: 5)).to eq([:blocked])
    logger.enqueue(nil)
    logger.enqueue(:dropped)
    release << true

    expect(written.pop(timeout: 5)).to eq([nil])
    logger.enqueue(false)
    expect(written.pop(timeout: 5)).to eq([false])
  ensure
    logger&.stop
  end
end
