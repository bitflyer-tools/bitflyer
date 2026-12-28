# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'notification worker recovery' do
  let(:disconnects) { Queue.new }
  let(:closes) { Queue.new }
  let(:transports) { [] }
  let(:client) { described_class.new(host: 'wss://example.com', key: nil, secret: nil) }
  let(:connection) { client.instance_variable_get(:@connection) }

  before do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(Bitflyer::Realtime::Transport).to receive(:new).and_wrap_original do |build, **options|
      build.call(**options).tap do |transport|
        transports << transport
        stub_socket(transport)
        transport.on(:close) { |error| closes << error }
      end
    end
    client.disconnected = ->(error) { disconnects << error }
  end

  after { client.shutdown }

  def stub_socket(transport)
    socket = instance_double(OpenSSL::SSL::SSLSocket, write: 1)
    allow(socket).to receive(:close).and_raise(Errno::EPIPE, "socket #{transports.size}")
    driver = instance_double(WebSocket::Driver::Client, state: :open, on: nil, start: nil, close: nil)
    allow(driver).to receive(:text) { |frame| transport.write(frame) }
    allow(WebSocket::Driver).to receive(:client).with(transport, max_length: kind_of(Integer)).and_return(driver)
    allow(transport).to receive(:connect_tls).and_return(socket)
    allow(transport).to receive(:read_messages)
  end

  def fail_next_start(worker)
    failed = false
    allow(Thread).to receive(:new).and_wrap_original do |start, *args, &block|
      if !failed && block.binding.receiver.equal?(worker)
        failed = true
        raise ThreadError, 'cannot start notification worker'
      end

      start.call(*args, &block)
    end
  end

  def monitor_two_timeouts
    stub_monitor_ticks
    allow(connection).to receive(:start_monitoring).and_call_original
    expect(connection.start_monitoring.join(5)).to be_a(Thread)
    expect(transports.size).to eq(2)
    expect(transports).to all(be_reconnectable)
    expect { client.shutdown }.not_to raise_error
  end

  def stub_monitor_ticks
    ticks = %i[timeout reconnect timeout]
    allow(connection.instance_variable_get(:@monitor_wakeup)).to receive(:wait)
    allow(connection).to receive(:wait_for_monitor_tick).and_wrap_original do |wait|
      next if ticks.empty?

      if ticks.shift == :timeout
        client.setup_by_response(json: '{"pingInterval":1,"pingTimeout":0}')
        client.last_ping_at = Time.now.to_i - 1
        client.send_ping
      end
      wait.call
    end
  end

  it 'keeps close observers and subsequent disconnects working when the disconnected worker cannot start' do
    fail_next_start(client.instance_variable_get(:@dispatcher).instance_variable_get(:@disconnect_notifications))
    monitor_two_timeouts
    expect(closes.pop(timeout: 5).message).to include('socket 1')
    expect(closes.pop(timeout: 5).message).to include('socket 2')
    expect(disconnects.pop(timeout: 5).message).to include('socket 2')
  end

  it 'keeps disconnects and subsequent close observers working when the observer worker cannot start' do
    fail_next_start(connection.instance_variable_get(:@close_observers).instance_variable_get(:@notifications))
    monitor_two_timeouts
    expect(disconnects.pop(timeout: 5).message).to include('socket 1')
    expect(disconnects.pop(timeout: 5).message).to include('socket 2')
    expect(closes.pop(timeout: 5).message).to include('socket 2')
  end
end
