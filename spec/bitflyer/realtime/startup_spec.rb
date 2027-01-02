# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'startup' do
  subject(:client) { described_class.new(host: 'wss://example.test', key: nil, secret: nil, debug: true) }

  let(:transport) { Bitflyer::Realtime::Transport.new }
  let(:logger) { Bitflyer::Realtime::DebugLogger.new }
  let(:failure) { ThreadError.new('cannot start monitor') }
  let(:writers) { Queue.new }

  before do
    @socket, @peer = Socket.pair(:UNIX, :STREAM, 0)
    allow(Bitflyer::Realtime::Transport).to receive(:new).and_return(transport)
    allow(Bitflyer::Realtime::DebugLogger).to receive(:new).and_return(logger)
    allow(logger).to receive(:write)
    allow(transport).to receive(:connect_tls).and_return(@socket)
    allow(transport).to receive(:write_outbound_frames).and_wrap_original do |write|
      writers << Thread.current
      write.call
    end
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring).and_raise(failure)
  end

  after do
    transport.close unless transport.closed?
    logger.stop
    @socket.close
    @peer.close
  end

  it 'stops logging and skips the monitor when the initial connection is cancelled' do
    allow(transport).to receive(:connect) { sleep }
    described_class.new(host: 'wss://example.test', key: nil, secret: nil, debug: true, cancel_connect: -> { true })

    expect(logger.instance_variable_get(:@worker).join(2)).to be_a(Thread)
  end

  it 'closes the connected socket and stops both transport workers and the debug logger' do
    expect { client }.to raise_error(failure)

    expect(@socket).to be_closed
    expect(transport).to be_closed
    expect(transport.thread.join(5)).to be_a(Thread)
    expect(writers.pop(timeout: 5).join(5)).to be_a(Thread)
    expect(logger.instance_variable_get(:@worker).join(5)).to be_a(Thread)
  end

  it 'preserves the monitor error and stops logging even if shutdown raises' do
    allow(transport).to receive(:close_for_shutdown).and_wrap_original do |close|
      close.call
      raise IOError, 'shutdown failed'
    end

    expect { client }.to raise_error(failure)
    expect(transport).to have_received(:close_for_shutdown)
    expect(logger.instance_variable_get(:@worker).join(5)).to be_a(Thread)
  end
end
