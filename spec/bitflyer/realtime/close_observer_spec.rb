# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'close observer dispatch' do
  let(:reasons) { Array.new(5) { |index| IOError.new("close #{index}") } }
  let(:driver) { instance_double(WebSocket::Driver::Client, state: :open, on: nil, start: nil) }
  let(:ready) { Queue.new }
  let(:observed) { Queue.new }
  let(:release) { Queue.new }

  before do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(WebSocket::Driver).to receive(:client).and_return(driver)
    close_reasons = reasons.dup
    allow(Bitflyer::Realtime::Transport).to receive(:new).and_wrap_original do |build, **options|
      socket = instance_double(OpenSSL::SSL::SSLSocket)
      allow(socket).to receive(:close).and_raise(close_reasons.shift)
      build.call(**options).tap do |transport|
        allow(transport).to receive(:connect_tls).and_return(socket)
        allow(transport).to receive(:read_messages)
      end
    end
    @client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    @client.ready = -> { ready << @client.websocket_client }
  end

  after do
    release.close
    @client&.shutdown
  end

  it 'reconnects and delivers a subsequent disconnect while the close observer is blocked' do
    original = @client.websocket_client
    original.on(:close) do |reason|
      observed << reason
      release.pop
    end
    original.close_for_shutdown
    expect(observed.pop(timeout: 5)).to equal(reasons.first)

    replacement = reconnect_until_ready
    @client.disconnected = ->(error) { observed << error }
    replacement.close_for_shutdown
    expect(observed.pop(timeout: 5)).to equal(reasons[1])
  end

  it 'keeps only the latest pending close across replacements and continues after an observer raises' do
    original = @client.websocket_client
    original.on(:close) do |reason|
      observed << [reason, Thread.current, original.reconnectable?]
      release.pop
      raise 'close observer failed'
    end
    original.close_for_shutdown
    reason, worker, reconnectable = observed.pop(timeout: 5)
    expect(reason).to equal(reasons.first)
    expect(worker).to be_a(Thread)
    expect(reconnectable).to be(true)

    3.times { close_replacement_with_observer }

    expect(observed).to be_empty
    release.close
    expect(observed.pop(timeout: 5)).to eq([reasons[3], worker, true])
    expect(worker.join(5)).to equal(worker)
    expect(observed).to be_empty

    replacement = reconnect_until_ready
    replacement.on(:close) { |error| observed << error }
    replacement.close_for_shutdown
    expect(observed.pop(timeout: 5)).to equal(reasons.last)
  end

  it 'delivers the latest pending close after the observer exits without another close' do
    original = @client.websocket_client
    original.on(:close) do |_reason|
      observed << Thread.current
      release.pop
      Thread.exit
    end
    original.close_for_shutdown
    worker = observed.pop(timeout: 5)
    expect(worker).to be_a(Thread)

    2.times do
      replacement = reconnect_until_ready
      replacement.on(:close) { |reason| observed << [Thread.current, reason] }
      replacement.close_for_shutdown
    end
    expect(observed).to be_empty

    release.close
    expect(worker.join(5)).to equal(worker)
    successor, reason = observed.pop(timeout: 5)
    expect(reason).to equal(reasons[2])
    expect(successor).to be_a(Thread)
    expect(successor).not_to equal(worker)
    expect(successor.join(5)).to equal(successor)
    expect(observed).to be_empty
  end

  def close_replacement_with_observer
    replacement = reconnect_until_ready
    replacement.on(:close) { |error| observed << [error, Thread.current, replacement.reconnectable?] }
    replacement.close_for_shutdown
    expect(replacement).to be_reconnectable
  end

  def reconnect_until_ready
    previous = @client.websocket_client
    @client.reconnect
    replacement = @client.websocket_client
    expect(replacement).not_to equal(previous)
    @client.setup_by_response(json: '{}')
    expect(ready.pop(timeout: 5)).to equal(replacement)
    replacement
  end
end
