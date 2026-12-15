# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'open and message observers across reconnects' do
  let(:socket) { instance_double(OpenSSL::SSL::SSLSocket, close: nil) }
  let(:driver) { instance_double(WebSocket::Driver::Client, state: :open, on: nil, start: nil) }
  let(:client) { described_class.new(host: 'wss://example.test', key: nil, secret: nil) }
  let(:ready) { Queue.new }
  let(:observed) { Queue.new }
  let(:release) { Queue.new }
  let(:limit) { Bitflyer::Realtime::Transport::MAX_PENDING_OBSERVERS }

  before do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(WebSocket::Driver).to receive(:client).and_return(driver)
    allow(Bitflyer::Realtime::Transport).to receive(:new).and_wrap_original do |build, **options|
      build.call(**options).tap do |transport|
        allow(transport).to receive(:connect_tls).and_return(socket)
        allow(transport).to receive(:read_messages)
      end
    end
    client.ready = -> { ready << client.websocket_client }
  end

  after do
    release.close
    client.shutdown
  end

  it 'shares one bounded queue across reconnects and discards closed connection notifications' do
    original = client.websocket_client
    original.on(:open) do
      observed << Thread.current
      release.pop
    end
    original.__send__(:dispatch_event, :open, nil)
    worker = observed.pop(timeout: 5)
    expect(worker).to be_a(Thread)
    original.close_for_shutdown

    3.times { reconnect_with_notifications.close_for_shutdown }
    current = reconnect_with_notifications

    expect(observed).to be_empty
    release.close
    expected = [:open, '0{}'] + Array.new(limit - 2) { |index| observer_message(index) }
    expect(expected.map { observed.pop(timeout: 5) }).to eq(expected.map { |event| [current, event, worker] })
    client.shutdown
    expect(worker.join(5)).to equal(worker)
    expect(observed).to be_empty
  end

  def reconnect_with_notifications
    client.reconnect
    transport = client.websocket_client
    transport.on(:open) { observed << [transport, :open, Thread.current] }
    transport.on(:message) { |message| observed << [transport, message.data, Thread.current] }
    transport.__send__(:dispatch_event, :open, nil)
    dispatch_message(transport, '0{}')
    expect(ready.pop(timeout: 5)).to equal(transport)
    limit.times { |index| dispatch_message(transport, observer_message(index)) }
    transport
  end

  def observer_message(index)
    "42#{JSON.generate(['observer_probe', index])}"
  end

  def dispatch_message(transport, data)
    transport.__send__(:dispatch_event, :message, WebSocket::Driver::MessageEvent.new(data))
  end
end
