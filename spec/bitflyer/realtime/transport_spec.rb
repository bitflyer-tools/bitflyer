# frozen_string_literal: true

require 'spec_helper'
require_relative '../../support/realtime_transports'
require 'stringio'
require 'timeout'

RSpec.describe Bitflyer::Realtime::Transport do
  include RealtimeTransports

  subject(:transport) { described_class.new }

  let(:socket) { instance_double(TCPSocket, close: nil) }
  let(:output) { StringIO.new(''.b) }
  let(:server) { WebSocket::Driver.server(output) }
  let(:events) { [] }
  let(:close_events) { Queue.new }
  let(:response) { Queue.new }
  let(:open_observer) { ->(_event) { events << :open } }
  let(:message_observer) { ->(message) { events << message.data } }

  before do
    allow(transport).to receive(:connect_tls).and_return(socket)
    server.on(:connect) { server.start }
    allow(socket).to receive(:write) do |request|
      server.parse(request)
      reply = drain_output
      response << reply unless reply.empty?
    end
    transport.on(:open, &open_observer)
    transport.on(:message, &message_observer)
    transport.on(:close) { |error| close_events << [error] }
  end

  after { transport.close_for_shutdown }

  def drain_output
    output.string.dup.tap do
      output.truncate(0)
      output.rewind
    end
  end

  def frame(payload)
    server.text(payload)
    drain_output
  end

  def receive_chunks(&chunks)
    pending = []
    allow(socket).to receive(:readpartial).with(16 * 1024) do
      pending = chunks.call(response.pop(true)) unless response.empty?
      pending.shift || begin
        wait_for_observers
        raise EOFError
      end
    end
    Timeout.timeout(2) do
      transport.connect('wss://example.test')
      transport.thread.join
    end
  end

  def wait_for_observers
    drained = Queue.new
    transport.instance_variable_get(:@observer_dispatcher).dispatch(transport, ->(_) { drained << true }, nil)
    drained.pop(timeout: 2)
  end

  def observer_worker
    dispatcher = transport.instance_variable_get(:@observer_dispatcher)
    dispatcher.instance_variable_get(:@worker).instance_variable_get(:@thread)
  end

  ['430[null]', '430["denied"]'].each do |early_ack|
    it "ignores #{early_ack} while authentication is queued and accepts success during the write" do
      driver = instance_double(WebSocket::Driver, state: :open, close: nil)
      transport.instance_variable_set(:@socket, socket)
      transport.instance_variable_set(:@driver, driver)
      allow(driver).to receive(:text) { |data| transport.write(data) }
      allow(transport).to receive(:connect)
      stub_transports(transport)
      allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
      client = Bitflyer.realtime_client('key', 'secret')
      session = client.websocket_client
      subscriptions = session.instance_variable_get(:@subscriptions)
      allow(subscriptions).to receive(:subscribe_channels).and_call_original

      session.handle_message(payload: double(data: '0{}'))
      session.handle_message(payload: double(data: early_ack))
      expect(subscriptions).not_to have_received(:subscribe_channels)
      expect(socket).not_to have_received(:close)

      expect(socket).to receive(:write).with(start_with('420["auth",')) do
        session.handle_message(payload: double(data: '430[null]'))
        expect(subscriptions).to have_received(:subscribe_channels).with(socket: transport, authenticated: true).once
      end
      transport.__send__(:flush_writes)
    ensure
      client&.shutdown
    end
  end

  it 'reports the HTTP status to the close observer when the upgrade is rejected' do
    receive_chunks { ["HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"] }

    error = an_instance_of(WebSocket::Driver::ProtocolError).and(have_attributes(message: /403/))
    expect(close_events.pop(timeout: 2)).to match([error])
    expect(events).to be_empty
    expect(socket).to have_received(:close).once
    expect(transport).to be_reconnectable
  end

  it 'rejects an invalid WebSocket accept key before delivering any messages' do
    receive_chunks do |upgrade|
      [upgrade.sub(/Sec-WebSocket-Accept: [^\r]+/i, 'Sec-WebSocket-Accept: invalid') + frame('ignored')]
    end

    error = an_instance_of(WebSocket::Driver::ProtocolError).and(have_attributes(message: /Sec-WebSocket-Accept/))
    expect(close_events.pop(timeout: 2)).to match([error])
    expect(events).to be_empty
    expect(socket).to have_received(:close).once
  end

  it 'delivers a 100 KiB payload in seven reads after the upgrade' do
    payload = 'x' * (100 * 1024)
    receive_chunks do |upgrade|
      data = frame(payload)
      [upgrade] + (0...data.bytesize).step(16 * 1024).map { |offset| data.byteslice(offset, 16 * 1024) }
    end

    expect(socket).to have_received(:readpartial).exactly(9).times # Upgrade, seven frame reads, EOF.
    expect(events).to eq([:open, payload])
    expect(close_events.pop(timeout: 2)).to eq([nil])
    expect(socket).to have_received(:write).once
    expect(socket).to have_received(:close).once
    expect(transport).to be_closed
  end

  it 'preserves frames across the upgrade boundary and drains each chunk in order' do
    receive_chunks do |upgrade|
      first = frame('first')
      [upgrade.byteslice(0...-1), upgrade.byteslice(-1, 1) + first.byteslice(0, 1),
       first.byteslice(1..) + frame('second') + frame("third \n")]
    end

    expect(events).to eq([:open, 'first', 'second', "third \n"])
    expect(close_events.pop(timeout: 2)).to eq([nil])
  end

  it 'delivers later messages after failing to start the open observer worker' do
    reader = nil
    worker_start_failed = false
    allow(Thread).to receive(:new).and_wrap_original do |start, *args, &block|
      if Thread.current.equal?(reader) && !worker_start_failed
        worker_start_failed = true
        raise ThreadError, 'cannot start observer worker'
      end

      start.call(*args, &block)
    end

    receive_chunks do |upgrade|
      reader = Thread.current
      [upgrade, frame('first') + frame('second')]
    end

    expect(worker_start_failed).to be(true)
    expect(events).to eq(%w[first second])
    expect(close_events.pop(timeout: 2)).to eq([nil])
  end

  context 'with a live reader' do
    subject(:transport) { described_class.new(lifecycle: lifecycle) }

    let(:lifecycle) { instance_spy(Bitflyer::Realtime::ConnectionLifecycle) }
    let(:incoming) { Queue.new }
    let(:messages) { Queue.new }
    let(:disconnects) { Queue.new }

    before do
      allow(socket).to receive(:readpartial) { incoming.pop || raise(EOFError) }
      allow(socket).to receive(:close) { incoming << nil }
      transport.on(:message) { |message| messages << message.data }
      transport.on(:close) { |error| disconnects << [error] }
      transport.connect('wss://example.test')
      incoming << response.pop(true)
    end

    after do
      transport.close_for_shutdown
      transport.thread.join(5)
    end

    it 'discards queued notifications on EOF while an observer is blocked' do
      release = Queue.new
      internally_handled = Queue.new
      allow(lifecycle).to receive(:transport_message) { |_, message| internally_handled << message.data }
      transport.on(:message) do |message|
        messages << message.data
        release.pop if message.data == 'blocked'
      end
      incoming << frame('blocked')
      expect(messages.pop(timeout: 2)).to eq('blocked')
      expect(internally_handled.pop(true)).to eq('blocked')

      limit = described_class::MAX_PENDING_OBSERVERS
      burst = Array.new(limit * 10, &:to_s)
      incoming << burst.map { |payload| frame(payload) }.join
      expect(burst.map { internally_handled.pop(timeout: 2) }).to eq(burst)
      incoming << nil
      expect(disconnects.pop(timeout: 2)).to eq([nil])

      worker = observer_worker
      release.close
      expect(worker.join(2)).to be_a(Thread)
      expect(messages).to be_empty
    ensure
      release.close
    end

    it 'dispatches messages from the same and later reads while a pong write is blocked' do
      pongs = Queue.new
      write_started = Queue.new
      release_write = Queue.new
      allow(socket).to receive(:write) do |request|
        write_started << Thread.current
        release_write.pop
        server.parse(request)
      end
      ticker = '42["lightning_ticker_BTC_JPY",{"ltp":10000}]'
      server.ping('probe') { pongs << :pong }
      incoming << (drain_output + frame(ticker))

      writer = write_started.pop(timeout: 2)
      expect(writer).to be_a(Thread)
      expect(messages.pop(timeout: 2)).to eq(ticker)
      incoming << frame('later chunk')
      expect(messages.pop(timeout: 2)).to eq('later chunk')
      expect(writer).not_to equal(transport.thread)
      release_write << true

      expect(pongs.pop(timeout: 2)).to eq(:pong)
      expect(socket).to have_received(:write).twice
    ensure
      release_write << true
    end

    it 'closes the connection when the automatic pong exceeds the configured write timeout' do
      stub_const('Bitflyer::Realtime::Transport::WRITE_TIMEOUT', 0.05)
      stalled = Queue.new
      allow(socket).to receive(:write) { stalled.pop }
      server.ping('probe')
      incoming << drain_output

      expect(disconnects.pop(timeout: 2)).to match([an_instance_of(Timeout::Error)])
      expect(transport).to be_closed
      expect(socket).to have_received(:close).once
    ensure
      stalled << true
    end

    it 'closes the socket and notifies the observer when writing the close frame fails' do
      incoming << frame('ready')
      expect(messages.pop(timeout: 2)).to eq('ready')
      allow(socket).to receive(:write).and_raise(Errno::EPIPE)

      transport.close

      expect(socket).to have_received(:write).with(start_with("\x88".b)).once
      expect(socket).to have_received(:close).once
      expect(transport).to be_closed
      expect(disconnects.pop(timeout: 2)).to eq([nil])
    end

    it 'writes a queued pong before replying to a peer close' do
      opcodes = Queue.new
      allow(socket).to receive(:write) { |request| opcodes << (request.getbyte(0) & 0x0f) }
      server.ping('probe')
      incoming << (drain_output + "\x88\x00".b)

      expect(disconnects.pop(timeout: 2)).to eq([nil])
      expect([opcodes.pop(true), opcodes.pop(true)]).to eq([0x0a, 0x08])
    end
  end

  it 'notifies the close observer when closing after EOF fails' do
    error = Errno::EPIPE.new
    allow(socket).to receive(:close).and_raise(error)

    receive_chunks { |upgrade| [upgrade] }

    expect(events).to eq([:open])
    expect(close_events.pop(timeout: 2)).to eq([error])
    expect(transport).to be_reconnectable
  end

  it 'preserves the handshake timeout when closing the socket also fails' do
    clock = 0
    allow(socket).to receive(:close).and_raise(Errno::EPIPE)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { clock }

    receive_chunks do |upgrade|
      clock += described_class::HANDSHAKE_TIMEOUT
      [upgrade.byteslice(0...-1), upgrade.byteslice(-1, 1)]
    end

    error = an_instance_of(Timeout::Error).and(have_attributes(message: 'WebSocket upgrade timed out'))
    expect(events).to be_empty
    expect(close_events.pop(timeout: 2)).to match([error])
    expect(socket).to have_received(:readpartial).once
    expect(socket).to have_received(:close).once
    expect(transport).to be_reconnectable
  end

  context 'with the realtime client' do
    subject(:transport) { build_transport }

    let(:incoming) { Queue.new }
    let(:reconnects) { Queue.new }
    let(:replacement) { described_class.new }
    let(:snapshots) { Queue.new }
    let(:disconnects) { Queue.new }
    let(:channel) { :lightning_board_snapshot_BTC_JPY }
    let(:limit) { described_class::MAX_MESSAGE_SIZE }
    let(:credentials) { { key: nil, secret: nil } }
    let(:setup_packet) { '0{}' }

    before do
      stub_transports(transport, replacement)
      allow(replacement).to receive(:connect) { |url| reconnects << url }
      allow(socket).to receive(:readpartial).with(described_class::READ_SIZE) do
        chunk = incoming.pop
        raise chunk if chunk.is_a?(Exception)

        chunk || raise(EOFError)
      end
      allow(socket).to receive(:close) { incoming << nil }
      allow(JSON).to receive(:parse).and_call_original
      server.on(:message) do |message|
        enqueue_frame(0x81, '431[null]') if message.data.start_with?('421["subscribe",')
      end

      @client = Bitflyer::Realtime::WebSocketClient.new(host: 'wss://example.test', **credentials)
      @client.disconnected = ->(error) { disconnects << error }
      @client.subscribe(channel_name: channel) { |snapshot| snapshots << snapshot }
      incoming << response.pop(timeout: 5)
      enqueue_frame(0x81, setup_packet) if setup_packet
    end

    after do
      @client&.shutdown
      transport.thread&.join(5)
      observer_worker&.join(5)
    end

    def enqueue_frame(first_byte, payload, trailing: ''.b)
      length = payload.bytesize
      header = length <= 125 ? [first_byte, length].pack('CC') : [first_byte, 127, length].pack('CCQ>')
      bytes = header + payload.b + trailing
      (0...bytes.bytesize).step(described_class::READ_SIZE) do |offset|
        incoming << bytes.byteslice(offset, described_class::READ_SIZE)
      end
    end

    def expect_subscription_ready
      snapshot = { 'mid_price' => 10_000, 'bids' => [], 'asks' => [] }
      enqueue_frame(0x81, "42#{JSON.generate([channel, snapshot])}")
      expect(snapshots.pop(timeout: 5)).to eq(snapshot)
    end

    context 'with a runtime subscription waiting for the socket writer' do
      let(:packets) { Queue.new }
      let(:failures) { Queue.new }
      let(:release_write) { Queue.new }
      let(:subscriptions) { @client.instance_variable_get(:@subscriptions) }
      let(:registry) { subscriptions.instance_variable_get(:@registry) }
      let(:started) { Queue.new }
      let(:subscribe_packet) { '422["subscribe","ticker"]' }

      before do
        expect_subscription_ready
        @now = 100_000
        allow(registry).to receive(:monotonic_milliseconds) { @now }
        @client.subscription_failed = ->(*args) { failures << args }
        dispatching = Queue.new
        server.on(:message) { |message| packets << message.data }
        allow(socket).to receive(:write) do |request|
          unless release_write.closed?
            started << true
            release_write.pop
          end
          server.parse(request)
        end
        allow(transport).to receive(:send).and_wrap_original do |send, packet, **options, &before_write|
          dispatching << true if packet == subscribe_packet
          send.call(packet, **options, &before_write)
        end

        @unrelated_writer = Thread.new { transport.send('unrelated') }
        expect(started.pop(timeout: 2)).to be(true)
        @subscription_writer = Thread.new { @client.subscribe(channel_name: :ticker) { nil } }
        expect(dispatching.pop(timeout: 2)).to be(true)
      end

      after do
        release_write.close
        @unrelated_writer&.join(5)
        @subscription_writer&.join(5)
      end

      def finish_writes
        release_write.close
        expect(@unrelated_writer.join(5)).to eq(@unrelated_writer)
        expect(@subscription_writer.join(5)).to eq(@subscription_writer)
        expect(packets.pop(timeout: 2)).to eq('unrelated')
      end

      def expire_after(milliseconds)
        @now += milliseconds
        subscriptions.expire(transport)
      end

      it 'writes the subscription and heartbeat while every write queues another pong' do
        @client.ping_interval = 1_000
        @client.last_ping_at = Time.now.to_i - 2
        heartbeat = Thread.new { @client.send_ping }
        Timeout.timeout(2) { Thread.pass until heartbeat.status == 'sleep' }

        16.times do
          transport.__send__(:parse, "\x89\x00".b)
          release_write << true
          expect(started.pop(timeout: 2)).to be(true)
          break if packets.size == 3
        end

        expect(packets.pop(true)).to eq('unrelated')
        expect(packets.size).to eq(2)
        expect([packets.pop(true), packets.pop(true)]).to contain_exactly(subscribe_packet, '2')
      ensure
        release_write.close
        heartbeat&.join(5)
      end

      it 'starts a full timeout window at the socket write and keeps other subscriptions active' do
        expire_after(11_000)
        expect(registry).to be_pending(:ticker)
        expect(failures).to be_empty

        finish_writes
        expect(packets.pop(timeout: 2)).to eq(subscribe_packet)
        expire_after(9_999)
        expect(registry).to be_pending(:ticker)
        expect(failures).to be_empty

        expire_after(1)
        error = Bitflyer::Realtime::SubscriptionRegistry::RUNTIME_TIMEOUT_ERROR
        expect(failures.pop(timeout: 2)).to eq([:ticker, error])
        expire_after(1)
        enqueue_frame(0x81, '432[null]')
        expect_subscription_ready
        expect(failures).to be_empty
        expect(transport).to be_open
      end

      it 'skips a canceled subscribe frame before writing to the socket' do
        @client.unsubscribe(channel_name: :ticker)

        finish_writes
        expect(packets).to be_empty
        expire_after(11_000)
        expect_subscription_ready
        expect(failures).to be_empty
      end
    end

    context 'with a blocked open observer' do
      let(:open_started) { Queue.new }
      let(:release_observer) { Queue.new }
      let(:open_observer) do
        lambda do |_event|
          open_started << true
          release_observer.pop
        end
      end

      it 'completes Socket.IO setup and becomes ready before the observer returns' do
        ready = Queue.new
        @client.ready = -> { ready << true }

        expect(open_started.pop(timeout: 2)).to be true
        expect(ready.pop(timeout: 2)).to be true
        expect_subscription_ready
      ensure
        release_observer.close
      end
    end

    it 'processes later market data and a pong while a message observer is blocked' do
      expect_subscription_ready
      release = Queue.new
      started = Queue.new
      pong = Queue.new
      heartbeat = @client.instance_variable_get(:@heartbeat)
      heartbeat.last_pong_at = nil
      allow(heartbeat).to receive(:receive_pong).and_wrap_original do |receive, **args|
        receive.call(**args)
        pong << heartbeat.last_pong_at
      end
      packet = "42#{JSON.generate([channel, { mid_price: 1 }])}"
      next_packet = "42#{JSON.generate([channel, { mid_price: 2 }])}"
      transport.on(:message) do |message|
        next unless message.data == packet

        started << message.data
        release.pop
      end

      enqueue_frame(0x81, packet, trailing: frame(next_packet) + frame('3'))
      expect(started.pop(timeout: 2)).to eq(packet)
      expect(snapshots.pop(timeout: 2)).to eq('mid_price' => 1)
      expect(snapshots.pop(timeout: 2)).to eq('mid_price' => 2)
      expect(pong.pop(timeout: 2)).to be_an(Integer)
    ensure
      release&.close
    end

    context 'with credentials' do
      let(:credentials) { { key: 'key', secret: 'secret' } }
      let(:channel) { :child_order_events }
      let(:setup_packet) { nil }
      let(:pongs) { Queue.new }
      let(:message_observer) { ->(message) { pongs << true if message.data == '3' } }

      it 'handles a pong from the same read while the authentication write is blocked' do
        write_started = Queue.new
        release_write = Queue.new
        packets = Queue.new
        server.on(:message) { |message| packets << message.data }
        allow(socket).to receive(:write) do |request|
          unless release_write.closed?
            write_started << Thread.current
            release_write.pop
          end
          server.parse(request)
        end

        enqueue_frame(0x81, '0{}', trailing: frame('3'))
        writer = write_started.pop(timeout: 2)
        expect(writer).to be_a(Thread)
        expect(writer).not_to equal(transport.thread)
        expect(pongs.pop(timeout: 2)).to be(true)

        release_write.close
        expect(packets.pop(timeout: 2)).to start_with('420["auth",')
        expect(packets).to be_empty
        enqueue_frame(0x81, '430[null]')
        expect(packets.pop(timeout: 2)).to eq('421["subscribe","child_order_events"]')
      ensure
        release_write.close
      end

      it 'closes the affected connection when writing authentication fails' do
        error = Errno::EPIPE.new
        allow(socket).to receive(:write).and_raise(error)
        enqueue_frame(0x81, '0{}')

        expect(disconnects.pop(timeout: 2)).to equal(error)
        expect(transport).to be_closed
        expect(socket).to have_received(:close).once
      end

      it 'reports when authentication cannot be queued and reconnects' do
        stub_const('Bitflyer::Realtime::Transport::MAX_OUTBOUND_BYTES', 64)

        enqueue_frame(0x81, '0{}')

        expect(disconnects.pop(timeout: 5)).to be_an(IOError)
          .and have_attributes(message: 'WebSocket outbound queue limit exceeded')
        expect(transport).to be_closed
        expect(socket).to have_received(:write).once # WebSocket upgrade only.
        expect(reconnects.pop(timeout: 5)).to eq('wss://example.test/socket.io/?transport=websocket')
      end
    end

    context 'with a raising open observer' do
      let(:open_observer) { ->(_event) { raise 'open observer failed' } }

      it 'processes the setup frame and becomes ready' do
        ready = Queue.new
        @client.ready = -> { ready << true }

        expect(ready.pop(timeout: 5)).to be true
        expect_subscription_ready
        expect(transport).to be_open
      end
    end

    context 'with a raising message observer' do
      let(:observed) { Queue.new }
      let(:message_observer) do
        lambda do |message|
          next unless message.data.start_with?('42')

          observed << message.data
          raise 'message observer failed'
        end
      end

      it 'delivers subsequent subscription messages on the same connection' do
        2.times do
          expect_subscription_ready
          expect(observed.pop(timeout: 5)).to start_with('42')
        end
        expect(transport).to be_open
        expect(disconnects).to be_empty
      end
    end

    it 'reports a read-side connection reset and reconnects after a live subscription' do
      expect_subscription_ready
      error = Errno::ECONNRESET.new

      incoming << error

      expect(disconnects.pop(timeout: 5)).to equal(error)
      expect(socket).to have_received(:close).once
      expect(reconnects.pop(timeout: 5)).to eq('wss://example.test/socket.io/?transport=websocket')
    end

    it 'bounds queued pongs and reconnects while an application write is blocked' do
      expect_subscription_ready
      writer_started = Queue.new
      release_writer = Queue.new
      parsed = Queue.new
      allow(socket).to receive(:write) do |request|
        if Thread.current[:hold_write]
          writer_started << true
          release_writer.pop
        end
        request.bytesize
      end
      allow(transport).to receive(:parse).and_wrap_original do |parse, data|
        parse.call(data)
        parsed << true if data.start_with?("\x89".b)
      end
      writer = Thread.new do
        Thread.current[:hold_write] = true
        transport.send('application write')
      end
      expect(writer_started.pop(timeout: 5)).to be(true)

      frame_limit = described_class::MAX_OUTBOUND_FRAMES
      frame_limit.times { enqueue_frame(0x89, 'ping') }
      Timeout.timeout(5) { frame_limit.times { parsed.pop } }
      expect(transport).to be_open

      enqueue_frame(0x89, 'overflow')
      expect(disconnects.pop(timeout: 5)).to be_a(IOError)
        .and have_attributes(message: 'WebSocket outbound queue limit exceeded')
      expect(socket).to have_received(:close).once
      expect(reconnects.pop(timeout: 5)).to eq('wss://example.test/socket.io/?transport=websocket')
    ensure
      release_writer&.push(true)
      writer&.join(5)
    end

    it 'rejects an application frame larger than the outbound byte limit' do
      expect_subscription_ready
      payload = 'x' * described_class::MAX_OUTBOUND_BYTES

      expect(transport.send(payload)).to be(false)
      expect(disconnects.pop(timeout: 5)).to be_a(IOError)
        .and have_attributes(message: 'WebSocket outbound queue limit exceeded')
    end

    { single: false, fragmented: true }.each do |kind, fragmented|
      it "delivers a snapshot at the limit and reconnects after rejecting a #{kind} oversized message" do
        snapshot = { 'mid_price' => 10_000, 'bids' => [{ 'price' => 9900, 'size' => 0.5 }], 'asks' => [] }
        packet = "42#{JSON.generate([channel, snapshot])}".ljust(limit)
        ping = "\x89\x00".b
        if fragmented
          enqueue_frame(0x01, packet.byteslice(0, limit / 2))
          enqueue_frame(0x80, packet.byteslice(limit / 2, limit / 2), trailing: ping)
        else
          enqueue_frame(0x81, packet, trailing: ping)
        end
        expect(snapshots.pop(timeout: 5)).to eq(snapshot)

        oversized = "#{packet} "
        if fragmented
          enqueue_frame(0x01, packet)
          enqueue_frame(0x80, ' ')
        else
          enqueue_frame(0x81, oversized)
        end

        expect(disconnects.pop(timeout: 5)).to be_a(WebSocket::Driver::ProtocolError)
          .and have_attributes(message: /length too large/)
        expect(reconnects.pop(timeout: 5)).to eq('wss://example.test/socket.io/?transport=websocket')
        expect(JSON).not_to have_received(:parse).with(oversized.delete_prefix('42'))
        expect(snapshots).to be_empty
      end
    end
  end
end

RSpec.describe Bitflyer::Realtime::Transport, '#connect URL validation' do
  subject(:transport) { described_class.new }

  {
    'ws://example.test' => 'Realtime connections require TLS',
    'wss:/socket' => 'Realtime connections require a TLS hostname'
  }.each do |url, message|
    it "rejects #{url} before opening a TCP connection" do
      expect(TCPSocket).not_to receive(:new)

      expect { transport.connect(url) }.to raise_error(ArgumentError, message)
      expect(transport).to be_closed
      expect(transport.thread).to be_nil
    end
  end
end
