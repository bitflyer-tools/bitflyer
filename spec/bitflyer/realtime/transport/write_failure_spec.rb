# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::Transport, 'write failures' do
  subject(:transport) { described_class.new(lifecycle: lifecycle) }

  let(:lifecycle) { instance_double(Bitflyer::Realtime::ConnectionLifecycle, handle_close: nil) }
  let(:socket) { OpenSSL::SSL::SSLSocket.allocate }
  let(:tcp) { instance_double(TCPSocket, close: nil) }
  let(:observed) { Queue.new }
  let(:timeout) { Timeout::Error.new('write timed out') }

  before do
    stub_const('Bitflyer::Realtime::Transport::MAX_OUTBOUND_BYTES', 4)
    allow(socket).to receive_messages(io: tcp, close: nil)
    transport.instance_variable_set(:@socket, socket)
    transport.on(:close) { |error| observed << [error] }
  end

  it 'rejects writes and aborts TLS after a write timeout' do
    allow(socket).to receive(:write).and_raise(timeout)
    expect_write_timeout
    expect_terminal_failure(timeout)
  end

  it 'rejects writes and aborts TLS after queue overflow' do
    expect_terminal_failure(overflow_queue)
  end

  it 'reports overflow when the in-flight write also times out' do
    overflow = nil
    allow(socket).to receive(:write) do
      overflow = overflow_queue
      raise timeout
    end

    expect_write_timeout
    expect_terminal_failure(overflow)
  end

  it 'closes TLS normally when idle' do
    transport.close_for_shutdown

    expect(socket).to have_received(:close).once
    expect(tcp).not_to have_received(:close)
    expect(observed.pop(timeout: 2)).to eq([nil])
  end

  it 'bypasses TLS during an in-flight write without reporting a failure' do
    allow(socket).to receive(:write) { transport.close_for_shutdown }
    transport.write('data')
    transport.__send__(:flush_writes)

    expect_tcp_close
    expect(observed.pop(timeout: 2)).to eq([nil])
  end

  def overflow_queue
    transport.write('oversized')
    raise 'Expected queue overflow'
  rescue IOError => e
    e
  end

  def expect_write_timeout
    transport.write('data')
    expect { transport.__send__(:flush_writes) }.to raise_error(timeout)
  end

  def expect_terminal_failure(error)
    expect(transport).to be_closed
    expect { transport.write('x') }.to raise_error(IOError, 'WebSocket is closed')
    transport.close_for_shutdown

    expect_tcp_close
    expect(lifecycle).to have_received(:handle_close)
      .with(socket: transport, error: equal(error), complete_close: anything)
    expect(observed.pop(timeout: 2)).to match([equal(error)])
  end

  def expect_tcp_close
    expect(tcp).to have_received(:close).once
    expect(socket).not_to have_received(:close)
  end
end
