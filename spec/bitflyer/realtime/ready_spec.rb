# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/realtime_transports'

describe 'Realtime ready notifications' do
  include RealtimeTransports

  let(:transport) { instance_double(Bitflyer::Realtime::Transport, reconnectable?: false, closed?: false, close_for_shutdown: nil) }
  let(:handlers) { {} }
  let(:notifications) { Queue.new }
  let(:callback) { -> { notifications << :ready } }

  before do
    stub_transports(transport)
    stub_connection(transport)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
  end

  after { @client&.shutdown }

  def stub_connection(socket)
    capture_lifecycle(socket, handlers)
    allow(socket).to receive(:connect) { handlers.fetch(:open).call }
  end

  def receive_message(data)
    handlers.fetch(:message).call(Struct.new(:data).new(data))
  end

  def reconnect(client)
    replacement = instance_double(Bitflyer::Realtime::Transport, closed?: false, close_for_shutdown: nil)
    stub_connection(replacement)
    stub_transports(replacement)
    allow(transport).to receive(:reconnectable?).and_return(true)
    client.websocket_client.reconnect
  end

  def capture_diagnostic
    original_stdout = $stdout
    IO.pipe do |reader, writer|
      writer.sync = true
      $stdout = writer
      yield
      expect(reader.wait_readable(5)).to be_truthy
      reader.gets
    ensure
      $stdout = original_stdout
    end
  end

  def run_setup_and_registration(client)
    start = Queue.new
    workers = [
      Thread.new do
        start.pop
        receive_message('0{}')
      end,
      Thread.new do
        start.pop
        client.ready = callback
      end
    ]

    workers.each { start << true }
    workers.each(&:value)
  end

  [[], %w[key secret]].each do |credentials|
    it "ignores replay until #{credentials.empty? ? 'public setup' : 'authentication'} succeeds" do
      allow(transport).to receive(:queue_text).and_yield
      client = @client = Bitflyer.realtime_client(*credentials)
      session = client.websocket_client
      connection = session.instance_variable_get(:@connection)
      allow(connection).to receive(:reset_backoff).and_call_original

      session.subscribe_channels
      client.ready = callback
      expect(notifications).to be_empty
      expect(connection).not_to have_received(:reset_backoff)

      receive_message('0{}')
      unless credentials.empty?
        expect(transport).to have_received(:queue_text).with(start_with('420["auth",')).once
        session.subscribe_channels(socket: transport)
        expect(notifications).to be_empty
        expect(connection).not_to have_received(:reset_backoff)
        receive_message('430[null]')
      end

      expect(notifications.pop(timeout: 5)).to eq(:ready)
      session.subscribe_channels
      expect(connection).to have_received(:reset_backoff).once
      expect(notifications).to be_empty
    end
  end

  it 'rejects caller-supplied authentication during replay' do
    client = @client = Bitflyer.realtime_client
    expect do
      client.websocket_client.subscribe_channels(authenticated: true)
    end.to raise_error(ArgumentError, /authenticated/)
  end

  it 'notifies a callback registered before setup once' do
    client = @client = Bitflyer.realtime_client
    client.ready = callback

    expect(notifications.size).to eq(0)
    receive_message('0{}')
    receive_message('0{}')

    expect(notifications.pop(timeout: 5)).to eq(:ready)
    expect(notifications).to be_empty
  end

  it 'notifies a callback registered after setup during construction once' do
    allow(transport).to receive(:connect) do
      handlers.fetch(:open).call
      receive_message('0{}')
    end

    client = @client = Bitflyer.realtime_client
    client.ready = -> { notifications << Thread.current }
    client.ready = callback

    expect(notifications.pop(true)).to eq(Thread.current)
    expect(notifications).to be_empty
  end

  %i[before after].each do |registration|
    it "contains a ready callback failure registered #{registration} setup and notifies again on reconnect" do
      client = @client = Bitflyer.realtime_client
      failing_callback = lambda do
        notifications << Thread.current
        raise 'private callback details'
      end

      diagnostic = capture_diagnostic do
        client.ready = failing_callback if registration == :before
        receive_message('0{}')
        client.ready = failing_callback if registration == :after
      end
      expect(diagnostic).to eq("Realtime callback failed\n")
      thread = notifications.pop(true)
      expect(thread).to equal(Thread.current) if registration == :after

      client.ready = callback
      expect(notifications).to be_empty
      handlers.fetch(:close).call(nil)
      reconnect(client)
      receive_message('0{}')
      expect(notifications.pop(timeout: 5)).to eq(:ready)
      expect(notifications).to be_empty
    end
  end

  it 'notifies once when setup and registration run concurrently and again after reconnect' do
    client = @client = Bitflyer.realtime_client
    run_setup_and_registration(client)
    expect(notifications.pop(timeout: 5)).to eq(:ready)

    handlers.fetch(:close).call(nil)
    client.ready = callback
    expect(notifications).to be_empty

    reconnect(client)
    receive_message('0{}')

    expect(notifications.pop(timeout: 5)).to eq(:ready)
    expect(notifications).to be_empty
  end

  it 'discards a pending notification on shutdown' do
    client = @client = Bitflyer.realtime_client
    receive_message('0{}')

    client.shutdown
    client.ready = callback

    expect(notifications).to be_empty
  end

  it 'waits for successful authentication before notifying' do
    allow(transport).to receive(:queue_text).and_yield
    client = @client = Bitflyer.realtime_client('key', 'secret')
    receive_message('0{}')
    client.ready = callback

    expect(notifications.size).to eq(0)
    receive_message('430[null]')

    expect(notifications.pop(timeout: 5)).to eq(:ready)
  end

  [nil, Errno::ECONNRESET.new].each do |error|
    it "preserves the replacement socket's pending notification after a stale close with #{error&.class || 'EOF'}" do
      replacement = instance_double(Bitflyer::Realtime::Transport, closed?: false, close_for_shutdown: nil)
      stub_connection(replacement)
      stub_transports(transport, replacement)
      allow(transport).to receive(:reconnectable?).and_return(true)
      client = @client = Bitflyer.realtime_client
      disconnected = []
      client.disconnected = ->(reason) { disconnected << reason }
      stale_handler = handlers.fetch(:close)

      client.websocket_client.reconnect
      receive_message('0{}')
      stale_handler.call(error)
      client.ready = callback
      client.ready = callback

      expect(notifications.size).to eq(1)
      expect(disconnected).to be_empty
    end
  end
end
