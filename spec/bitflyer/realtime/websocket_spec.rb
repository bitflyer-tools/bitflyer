# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'
require_relative '../../support/realtime_transports'
require 'timeout'
require_relative '../../support/blocked_stdout'
require_relative '../../support/subscription_writes'

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'transport observers' do
  include RealtimeTransports
  let(:transport) { build_transport }
  let(:socket) { instance_double(OpenSSL::SSL::SSLSocket, close: nil) }
  let(:driver) { instance_double(WebSocket::Driver::Client, state: :open, start: nil, text: true, close: nil) }
  let!(:driver_handlers) { {} }
  let(:client) { described_class.new(host: 'wss://example.test', key: nil, secret: nil) }

  before do
    stub_transports(transport)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(transport).to receive(:connect_tls).and_return(socket)
    allow(transport).to receive(:read_messages)
    allow(WebSocket::Driver).to receive(:client).and_return(driver)
    allow(driver).to receive(:on) { |event, &handler| driver_handlers[event] = handler }
    allow(driver).to receive(:text) { |frame| transport.write(frame) }
    allow(socket).to receive(:write) { |frame| frame.bytesize }
    allow(driver).to receive(:parse) { |data| driver_handlers.fetch(:message).call(double(data: data)) }
  end

  after do
    client.shutdown
    transport.thread&.join(5)
  end

  it 'allows reconnection after session reset and before disconnect notification' do
    socket = client.websocket_client
    protocol = client.instance_variable_get(:@protocol)
    dispatcher = client.instance_variable_get(:@dispatcher)
    states = []
    allow(protocol).to receive(:reset).and_wrap_original do |reset|
      reset.call
      states << [:reset, socket.reconnectable?]
    end
    allow(dispatcher).to receive(:dispatch_disconnected) do
      states << [:disconnected, socket.reconnectable?]
    end

    socket.close
    expect(states).to eq([[:reset, false], [:disconnected, true]])
  end

  it 'runs lifecycle handlers and observers for open, message, and close' do
    book = client.order_book(product_code: 'BTC_JPY')
    protocol = client.instance_variable_get(:@protocol)
    allow(protocol).to receive(:opened).and_call_original
    disconnected = Queue.new
    client.disconnected = ->(error) { disconnected << [error] }
    observed = Queue.new
    exposed_transport = client.websocket_client
    exposed_transport.on(:open) { observed << :open }
    exposed_transport.on(:message) { |payload| observed << payload.data }
    exposed_transport.on(:close, &->(error) { observed << [:close, error, book.current] })

    driver_handlers.fetch(:open).call(nil)
    greeting = '0{}'
    snapshot = '42["lightning_board_snapshot_BTC_JPY",{"bids":[{"price":8,"size":1}],"asks":[]}]'
    [greeting, '431[null]', snapshot].each { |frame| exposed_transport.__send__(:parse, frame) }

    expect(protocol).to have_received(:opened).once
    expect(book.current.best_bid.price).to eq(8)
    expect(Array.new(4) { observed.pop(timeout: 5) }).to eq([:open, greeting, '431[null]', snapshot])

    exposed_transport.close

    expect(book.current).to be_nil
    expect(disconnected.pop(timeout: 5)).to eq([nil])
    expect(disconnected).to be_empty
    expect(observed.pop(timeout: 5)).to eq([:close, nil, nil])
    expect(observed).to be_empty
  end
end

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'pong timeout recovery' do
  include RealtimeTransports
  it 'reports a disconnected callback failure and delivers later disconnects after reconnecting' do
    original = build_transport
    replacement = build_transport
    driver = instance_double(WebSocket::Driver::Client, state: :open, on: nil, start: nil, text: true, close: nil)
    socket = instance_double(OpenSSL::SSL::SSLSocket, close: nil)
    replacement_socket = instance_double(OpenSSL::SSL::SSLSocket, close: nil)
    reconnect_attempts = Queue.new
    warnings = Queue.new
    later_disconnects = Queue.new
    [original, replacement].each do |transport|
      allow(WebSocket::Driver).to receive(:client).with(transport, max_length: kind_of(Integer)).and_return(driver)
      allow(transport).to receive(:read_messages)
    end
    allow(driver).to receive(:text).with('2') do
      original.write('2')
      true
    end
    allow(socket).to receive(:write).with('2').and_return(1)
    allow(original).to receive(:connect_tls).and_return(socket)
    allow(replacement).to receive(:connect_tls).and_return(replacement_socket)
    allow(replacement).to receive(:connect).and_wrap_original do |connect, url|
      connect.call(url)
      reconnect_attempts << url
    end
    stub_transports(original, replacement)

    client = described_class.new(host: 'wss://example.com', key: nil, secret: nil)
    allow(client.instance_variable_get(:@dispatcher)).to receive(:warn).and_wrap_original do |warn, message|
      warn.call(message)
      warnings << true
    end
    expect do
      client.disconnected = ->(_) { raise 'callback failed' }
      client.setup_by_response(json: '{"pingInterval":1,"pingTimeout":1}')
      client.last_ping_at = Time.now.to_i - 1

      expect(Timeout.timeout(5) { reconnect_attempts.pop }).to eq('wss://example.com/socket.io/?transport=websocket')
      expect(warnings.pop(timeout: 5)).to be(true)
      client.disconnected = ->(error) { later_disconnects << [error] }
      replacement.close
      expect(later_disconnects.pop(timeout: 5)).to eq([nil])
      expect { client.shutdown }.not_to raise_error
    end.to output("Realtime disconnected callback failed\n").to_stderr
    expect(socket).to have_received(:close).once
  ensure
    client&.shutdown
  end
end

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'blocked close notifications' do
  include RealtimeTransports
  {
    reader: nil,
    pong_timeout: nil,
    pong_timeout_with_tls_close_error: Errno::EPIPE,
    pong_timeout_with_blocked_close_observer: Errno::EPIPE,
    pong_timeout_with_raising_close_observer: nil
  }.each do |trigger, close_error|
    it "reaches readiness on a replacement while the #{trigger} close notification is blocked" do
      original = build_transport
      replacement = build_transport
      driver = instance_double(WebSocket::Driver::Client, state: :open, on: nil, start: nil, text: true, close: nil)
      socket = instance_double(OpenSSL::SSL::SSLSocket)
      eof = Queue.new
      release = Queue.new
      disconnected = Queue.new
      ready = Queue.new
      reconnected = Queue.new
      allow(socket).to receive(:readpartial) { eof.pop; raise EOFError }
      allow(socket).to receive(:close) do
        eof << true
        raise close_error if close_error
      end
      allow(WebSocket::Driver).to receive(:client).with(original, max_length: kind_of(Integer)).and_return(driver)
      allow(driver).to receive(:text) { |frame| original.write(frame) }
      allow(socket).to receive(:write) { |frame| frame.bytesize }
      allow(original).to receive(:connect_tls).and_return(socket)
      allow(replacement).to receive_messages(connect: nil, closed?: false)
      allow(replacement).to receive(:send) { |_, &before_write| before_write.call }
      stub_transports(original, replacement)

      client = described_class.new(host: 'wss://example.com', key: nil, secret: nil)
      original.on(:close) { raise 'observer failed' } if trigger == :pong_timeout_with_raising_close_observer
      allow(client.instance_variable_get(:@connection)).to receive(:reconnect).and_wrap_original do |reconnect|
        reconnect.call
        reconnected << client.websocket_client
      end
      client.ready = -> { ready << client.websocket_client }
      callback = lambda do |error|
        disconnected << [error, original.reconnectable?, client.instance_variable_get(:@subscriptions).instance_variable_get(:@session_ready), Thread.current]
        release.pop
      end
      if trigger == :pong_timeout_with_blocked_close_observer
        original.on(:close, &callback)
      else
        client.disconnected = callback
      end
      client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |_| }
      client.setup_by_response(json: '{"pingInterval":100000,"pingTimeout":1}')
      client.acknowledge_subscription(id: 1, json: '[null]', socket: original)
      expect(ready.pop(timeout: 5)).to equal(original)

      if trigger == :reader
        eof << true
      else
        client.last_ping_at = Time.now.to_i - 120
      end

      notification = disconnected.pop(timeout: 5)
      expect(notification).to match([close_error, true, false, an_instance_of(Thread)])
      callback_thread = notification.last
      expect(reconnected.pop(timeout: 5)).to equal(replacement)
      client.setup_by_response(json: '{}', socket: replacement)
      expect(replacement).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
      client.acknowledge_subscription(id: 1, json: '[null]', socket: replacement)
      expect(ready.pop(timeout: 5)).to equal(replacement)
      expect(callback_thread).to be_alive
      expect(original.thread.join(5)).to equal(original.thread)
      original.close
      expect(socket).to have_received(:close).once
      expect(disconnected).to be_empty
    ensure
      release << true
      eof << true
      client&.shutdown
      original&.thread&.join(5)
      callback_thread&.join(5)
    end
  end
end

RSpec.describe Bitflyer::Realtime::WebSocketClient, 'WebSocket handshakes' do
  include RealtimeTransports
  let(:transport_class) { Bitflyer::Realtime::Transport }
  let(:original) { transport_class.new }
  let(:replacement) { transport_class.new }
  let(:client) { described_class.new(host: 'wss://example.com', key: nil, secret: nil) }
  let(:handlers) { Hash.new { |sockets, transport| sockets[transport] = {} } }
  let(:setup_message) { Struct.new(:data).new('0{}') }

  before do
    [original, replacement].each do |transport|
      allow(transport).to receive(:connect)
      allow(transport).to receive_messages(open?: false, closed?: false, reconnectable?: false)
      capture_lifecycle(transport, handlers[transport])
      allow(transport).to receive(:close_for_shutdown) { handlers[transport].fetch(:close).call(nil) }
    end
    stub_transports(original, replacement)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @now }
    @now = 100_000
  end

  after { client.shutdown }

  it 'exposes the active transport as read-only' do
    expect(client.websocket_client).to equal(original)
    expect(client).not_to respond_to(:websocket_client=)
  end

  it 'keeps a pending handshake on the same socket across monitor ticks beyond the former client timeout' do
    notifications = Queue.new
    client.ready = -> { notifications << true }

    11.times do
      @now += 1_000
      client.__send__(:poll_transport)
      client.reconnect
    end
    allow(original).to receive(:open?).and_return(true)
    handlers[original].fetch(:open).call
    handlers[original].fetch(:message).call(setup_message)

    expect(client.websocket_client).to equal(original)
    expect(original).not_to have_received(:close_for_shutdown)
    expect(replacement).not_to have_received(:connect)
    expect(notifications.pop(timeout: 5)).to be(true)
  end

  it 'retries a closed socket and ignores its late events' do
    disconnected = Queue.new
    client.disconnected = ->(error) { disconnected << error }
    allow(original).to receive(:reconnectable?).and_return(true)
    handlers[original].fetch(:close).call(nil)
    client.reconnect
    handlers[original].fetch(:open).call
    handlers[original].fetch(:message).call(setup_message)
    handlers[original].fetch(:close).call(nil)

    expect(client.websocket_client).to equal(replacement)
    expect(client.last_pong_at).to be_nil
    expect(Timeout.timeout(5) { disconnected.pop }).to be_nil
    expect(disconnected).to be_empty
  end

  it 'delivers only the latest pending close on the same worker after a burst of reconnects' do
    notifications = Queue.new
    release = Queue.new
    first_error = IOError.new('first close')
    stub_transports(*([original, replacement] * 11))
    [original, replacement].each { |transport| allow(transport).to receive(:reconnectable?).and_return(true) }
    client.disconnected = lambda do |error|
      notifications << [error, Thread.current]
      release.pop if error.equal?(first_error)
    end

    handlers[original].fetch(:close).call(first_error)
    first_notification = notifications.pop(timeout: 5)
    expect(first_notification).to match([first_error, an_instance_of(Thread)])
    worker = first_notification.last

    errors = Array.new(20) { |index| IOError.new("close #{index}") }
    errors.each do |error|
      previous = client.websocket_client
      client.reconnect
      expect(client.websocket_client).not_to equal(previous)
      handlers[client.websocket_client].fetch(:close).call(error)
    end

    expect(worker).to be_alive
    expect(notifications).to be_empty
    release << true
    expect(worker.join(5)).to equal(worker)
    expect(notifications.pop(timeout: 5)).to eq([errors.last, worker])
    expect(notifications).to be_empty

    client.reconnect
    handlers[client.websocket_client].fetch(:close).call(nil)
    expect(notifications.pop(timeout: 5)).to match([nil, an_instance_of(Thread)])
  ensure
    release << true
    worker&.join(5)
  end

  it 'keeps the replacement setup deadline when an old setup frame is already being dispatched' do
    allow(replacement).to receive(:close)
    client.ready = -> { @ready = true }
    payload = double(data: nil)
    allow(payload).to receive(:data) do
      allow(original).to receive(:reconnectable?).and_return(true)
      client.reconnect
      handlers[replacement].fetch(:open).call
      '0{}'
    end

    handlers[original].fetch(:message).call(payload)

    expect(@ready).to be_nil
    @now += 10_000
    expect(client.instance_variable_get(:@protocol).session_expired?(replacement)).to be(true)
    expect(replacement).to have_received(:close).once
  end

  context 'with credentials' do
    let(:client) { described_class.new(host: 'wss://example.com', key: 'key', secret: 'secret') }

    ['430[null]', '430["denied"]'].each do |frame|
      it "keeps the replacement authentication deadline when dispatching an old #{frame} frame" do
        allow(original).to receive(:queue_text).and_yield
        allow(replacement).to receive(:queue_text).and_yield
        allow(replacement).to receive(:close)
        client.ready = -> { @ready = true }
        handlers[original].fetch(:open).call
        handlers[original].fetch(:message).call(setup_message)
        payload = double(data: nil)
        allow(payload).to receive(:data) do
          allow(original).to receive(:reconnectable?).and_return(true)
          client.reconnect
          handlers[replacement].fetch(:open).call
          handlers[replacement].fetch(:message).call(setup_message)
          frame
        end

        handlers[original].fetch(:message).call(payload)

        expect(@ready).to be_nil
        expect(replacement).not_to have_received(:close)
        @now += 10_000
        expect(client.instance_variable_get(:@protocol).session_expired?(replacement)).to be(true)
        expect(replacement).to have_received(:close).once
      end
    end
  end

  it 'starts the setup deadline when a pending WebSocket opens' do
    expect(client.websocket_client).to equal(original)
    allow(original).to receive(:open?).and_return(true)
    allow(original).to receive(:close)

    @now += 9_000
    handlers[original].fetch(:open).call

    @now += 1_000
    client.__send__(:poll_transport)
    expect(original).not_to have_received(:close)

    @now += 9_000
    client.__send__(:poll_transport)
    expect(original).to have_received(:close).once
  end
end

describe Bitflyer::Realtime::WebSocketClient do
  include RealtimeTransports
  include SubscriptionWrites

  let(:socket) do
    instance_double(Bitflyer::Realtime::Transport, thread: nil, open?: true, closed?: false, reconnectable?: false, send: nil,
                    queue_text: nil, close: nil, close_for_shutdown: nil)
  end
  let(:handlers) { {} }

  before do
    capture_lifecycle(socket, handlers)
    stub_transports(socket)
    allow(socket).to receive(:queue_text).and_yield
    allow(socket).to receive(:connect) { connect_socket }
    allow(socket).to receive(:send) { |_, &before_write| before_write&.call }
  end

  after { @client&.shutdown }

  def connect_socket
    attempt = @attempts.shift
    raise attempt if attempt

    handlers.fetch(:open).call
    @reconnected&.push(true)
  end

  it 'exposes the realtime client connection as read-only' do
    @attempts = []
    @client = Bitflyer.realtime_client

    expect(@client.websocket_client).to be_a(described_class)
    expect(@client).not_to respond_to(:websocket_client=)
  end

  def receive_message(data)
    handlers.fetch(:message).call(double('WebSocket payload', data: data))
  end

  it 'replays subscriptions registered during the initial outage once the session is ready' do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    @attempts = [SocketError.new('DNS lookup failed'), nil]
    @client = Bitflyer.realtime_client

    events = Queue.new
    @client.ticker_btc_jpy = ->(event) { events << event }
    @client.websocket_client.reconnect
    @client.executions_btc_jpy = ->(_event) {}
    ready = Queue.new
    @client.ready = -> { ready << true }
    expect(socket).not_to have_received(:send)

    receive_message('0{}')
    expect(socket).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
    expect(socket).to have_received(:send).with('422["subscribe","lightning_executions_BTC_JPY"]').once

    receive_message('42["lightning_ticker_BTC_JPY",{"ltp":100}]')
    expect(events.pop(timeout: 5)).to eq({ 'ltp' => 100 })
    receive_message('431[null]')
    expect(ready).to be_empty
    receive_message('432[null]')
    expect(ready.pop(timeout: 5)).to be(true)
  end

  it 'stops delivering events from the current frame when a subscription callback shuts down' do
    @attempts = [nil]
    @client = Bitflyer.realtime_client
    events = []
    completed = Queue.new
    @client.ticker_btc_jpy = lambda do |event|
      events << event
      @client.shutdown
      completed << Thread.current
    end
    receive_message('0{}')

    receive_message('42["lightning_ticker_BTC_JPY",{"ltp":100},{"ltp":101}]')

    worker = completed.pop(timeout: 5)
    expect(worker).to be_a(Thread)
    expect(worker.join(5)).to eq(worker)
    expect(events).to eq([{ 'ltp' => 100 }])
  end

  it 'delivers retained events in receive order across channels and drops new events when full' do
    stub_const("Bitflyer::Realtime::CallbackQueue::CALLBACK_QUEUE_LIMIT", 2)
    @attempts = [nil]
    @client = Bitflyer.realtime_client
    release = Queue.new
    events = Queue.new
    @client.ticker_btc_jpy = lambda do |event|
      events << event
      release.pop if event.zero?
    end
    @client.executions_btc_jpy = ->(event) { events << event }

    receive_message('42["lightning_ticker_BTC_JPY",0]')
    expect(events.pop(timeout: 5)).to eq(0)
    receive_message('42["lightning_executions_BTC_JPY",1]')
    receive_message('42["lightning_ticker_BTC_JPY",2]')
    expect(@client.take_callback_overflow).to be(false)
    Timeout.timeout(5) { 10.times { receive_message('42["lightning_ticker_BTC_JPY",99]') } }
    expect(@client.take_callback_overflow).to be(true)
    expect(@client.take_callback_overflow).to be(false)
    release << true
    expect([events.pop(timeout: 5), events.pop(timeout: 5)]).to eq([1, 2])

    receive_message('42["lightning_ticker_BTC_JPY",3]')
    expect(events.pop(timeout: 5)).to eq(3)
  ensure
    release << true
  end

  it 'skips sizing market data dropped by a count-saturated callback queue' do
    stub_const("Bitflyer::Realtime::CallbackQueue::CALLBACK_QUEUE_LIMIT", 1)
    @attempts = [nil]
    @client = Bitflyer.realtime_client
    sizer = Bitflyer::Realtime.const_get(:CallbackPayloadSize)
    allow(sizer).to receive(:measure).and_call_original
    release = Queue.new
    events = Queue.new
    @client.ticker_btc_jpy = lambda do |event|
      events << event
      release.pop
    end

    receive_message('42["lightning_ticker_BTC_JPY",0]')
    expect(events.pop(timeout: 5)).to eq(0)
    receive_message('42["lightning_ticker_BTC_JPY",1]')
    expect(sizer).to have_received(:measure).with(1, anything)

    receive_message('42["lightning_ticker_BTC_JPY",2]')
    expect(sizer).not_to have_received(:measure).with(2, anything)

    release << true
    expect(events.pop(timeout: 5)).to eq(1)
  ensure
    release << true
  end

  it 'waits for the replacement session before sending new subscriptions' do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    @attempts = [nil, nil]
    @client = Bitflyer.realtime_client
    receive_message('0{}')

    allow(socket).to receive(:reconnectable?).and_return(true)
    @client.websocket_client.reconnect
    @client.ticker_btc_jpy = ->(_event) {}
    expect(socket).not_to have_received(:send)

    receive_message('0{}')
    expect(socket).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
  end

  def measure_retries(random:, ticks:)
    wakeup = ConditionVariable.new
    waiting = Queue.new
    delays = []
    now = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    allow(ConditionVariable).to receive(:new).and_return(wakeup)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:rand).and_return(random)
    allow(wakeup).to receive(:wait).and_wrap_original do |wait, lock, delay|
      delays << delay
      if delays.size == ticks
        waiting << true
        wait.call(lock, delay)
      else
        now += (delay * 1000).to_i
      end
    end

    @client = Bitflyer.realtime_client
    allow(ConditionVariable).to receive(:new).and_call_original
    yield @client if block_given?
    Timeout.timeout(5) { waiting.pop }
    Timeout.timeout(5) { @client.shutdown }
    delays
  end

  it 'increases retry delays to a cap and interrupts the capped wait on shutdown' do
    @attempts = Array.new(8) { Errno::ECONNREFUSED.new }

    expect(measure_retries(random: 0.5, ticks: 8)).to eq([0.75, 1.5, 3, 6, 12, 22.5, 22.5, 22.5])
    expect(socket).to have_received(:connect).exactly(8).times
  end

  it 'builds the TLS trust store once despite repeated connection refusals' do
    allow(Bitflyer::Realtime::Transport).to receive(:default_ssl_context).and_call_original
    @attempts = Array.new(8) { Errno::ECONNREFUSED.new }

    measure_retries(random: 0.5, ticks: 8)

    expect(socket).to have_received(:connect).exactly(8).times
    expect(Bitflyer::Realtime::Transport).to have_received(:default_ssl_context).once
  end

  it 'uses different retry delays across clients with different jitter samples' do
    delays = [0.25, 0.75].map do |random|
      @attempts = [Errno::ECONNREFUSED.new, Errno::ECONNREFUSED.new]
      measure_retries(random: random, ticks: 2)
    end

    expect(delays).to eq([[0.625, 1.25], [0.875, 1.75]])
  end

  it 'resets the delay when a session becomes ready before disconnecting' do
    @attempts = [Errno::ECONNREFUSED.new, Errno::ECONNREFUSED.new, nil, Errno::ECONNREFUSED.new]
    allow(socket).to receive(:connect) do
      connect_socket
      receive_message('0{}')
      allow(socket).to receive_messages(open?: false, closed?: true, reconnectable?: true)
      handlers.fetch(:close).call(nil)
    end

    expect(measure_retries(random: 0.5, ticks: 4)).to eq([0.75, 1.5, 0.75, 1.5])
    expect(socket).to have_received(:connect).exactly(4).times
  end

  { 'rejected' => 22.5, 'recovered' => 0.75 }.each do |status, delay|
    it "uses a reconnect delay of #{delay} when the setup subscription is #{status}" do
      configured = Queue.new
      readiness = Queue.new
      @attempts = Array.new(6) { Errno::ECONNREFUSED.new }
      allow(socket).to receive(:connect) do
        connect_socket
        client = configured.pop(timeout: 5)
        receive_message('0{}')
        receive_message('431["rejected"]')
        if status == 'recovered'
          client.subscribe(:ticker) {}
          wait_for_subscription_writes(client.websocket_client)
          receive_message('432[null]')
        end
        client.ready = -> { readiness << true }
        allow(socket).to receive_messages(open?: false, closed?: true, reconnectable?: true)
        handlers.fetch(:close).call(nil)
      end

      delays = measure_retries(random: 0.5, ticks: 7) do |client|
        client.subscribe(:ticker) {}
        configured << client
      end

      expect(delays).to eq([0.75, 1.5, 3, 6, 12, 22.5, delay])
      expect(readiness).to be_empty
    end
  end

  it 'reconnects and shuts down while debug stdout is blocked by a full pipe' do
    @attempts = [nil, nil]
    @reconnected = Queue.new
    allow(socket).to receive(:reconnectable?).and_return(true)
    original_stdout = $stdout

    IO.pipe do |_reader, writer|
      writer.sync = true
      nil while writer.write_nonblock('x' * 4096, exception: false) != :wait_writable
      nil while writer.write_nonblock('x', exception: false) != :wait_writable
      $stdout = writer

      @client = described_class.new(host: 'wss://example.test', key: nil, secret: nil, debug: true)
      expect(@reconnected.pop(timeout: 5)).to be(true)
      expect(@reconnected.pop(timeout: 5)).to be(true)
      Timeout.timeout(5) { @client.shutdown }
      expect(writer.write_nonblock('x', exception: false)).to eq(:wait_writable)
    end
  ensure
    $stdout = original_stdout
  end

  [false, true].each do |debug|
    it "reaches readiness after startup fails with a broken stdout pipe and debug=#{debug}" do
      @attempts = [Errno::ENETDOWN.new, Errno::ECONNREFUSED.new, nil]
      @reconnected = Queue.new
      ready = Queue.new
      original_stdout = $stdout

      IO.pipe do |reader, writer|
        reader.close
        writer.sync = true
        $stdout = writer
        @client = described_class.new(host: 'wss://example.test', key: nil, secret: nil, debug: debug)
        @client.ready = -> { ready << true }

        expect(@reconnected.pop(timeout: 5)).to be(true)
        receive_message('0{}')
        expect(ready.pop(timeout: 5)).to be(true)
        expect(socket).to have_received(:connect).exactly(3).times
      ensure
        $stdout = original_stdout
      end
    end
  end

  it 'keeps the monitor alive after a refused retry' do
    @attempts = [SocketError.new('DNS lookup failed'), Errno::ECONNREFUSED.new, nil]
    @reconnected = Queue.new

    @client = Bitflyer.realtime_client

    Timeout.timeout(5) { @reconnected.pop }
    expect(socket).to have_received(:connect).exactly(3).times
    expect(@client.websocket_client.websocket_client).to eq(socket)
  end

  it 'keeps the monitor alive after reconnect errors outside the hardcoded whitelist' do
    @attempts = [SocketError.new('DNS lookup failed'), IOError.new('Connection failed'), nil]
    @reconnected = Queue.new

    @client = Bitflyer.realtime_client

    Timeout.timeout(5) { @reconnected.pop }
    expect(socket).to have_received(:connect).exactly(3).times
    expect(@client.websocket_client.websocket_client).to eq(socket)
  end

  it 'keeps the monitor alive after a broken WebSocket upgrade write and replays subscriptions once reconnected' do
    @attempts = [Errno::EPIPE.new, nil]
    @reconnected = Queue.new
    @client = Bitflyer.realtime_client
    events = Queue.new
    @client.ticker_btc_jpy = ->(event) { events << event }

    Timeout.timeout(5) { @reconnected.pop }
    expect(socket).to have_received(:connect).twice
    expect(socket).to have_received(:close_for_shutdown).once

    receive_message('0{}')
    expect(socket).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once

    receive_message('42["lightning_ticker_BTC_JPY",{"ltp":100}]')
    expect(events.pop(timeout: 5)).to eq({ 'ltp' => 100 })
  end

  context 'with a monitored session' do
    let(:pongs) { Queue.new }
    let(:notifications) { Queue.new }
    let(:replacement) do
      instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, queue_text: nil, close: nil,
                      close_for_shutdown: nil, open?: true, closed?: false, reconnectable?: false)
    end

    before do
      @attempts = [nil]
      @reconnected = Queue.new
      @session_time = 0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @session_time }
      allow(socket).to receive(:close) do
        allow(socket).to receive_messages(open?: false, closed?: true, reconnectable?: true)
        handlers.fetch(:close).call(nil)
      end
      replacement_handlers = {}
      allow(replacement).to receive(:queue_text).and_yield
      stub_transports(socket, replacement)
      capture_lifecycle(replacement, replacement_handlers)
      allow(replacement).to receive(:connect) do
        handlers.replace(replacement_handlers)
        handlers.fetch(:open).call
        @reconnected << true
      end
      allow(socket).to receive(:connect) { handlers.fetch(:open).call }
      [socket, replacement].each do |transport|
        allow(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
          before_write.call
          receive_message('3')
          after_write.call
          pongs << true
          true
        end
      end
    end

    it 'keeps expiring runtime subscriptions and reconnects after callback worker startup fails' do
      stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 1)
      @client = Bitflyer.realtime_client
      @client.subscription_failed = ->(channel, error) { notifications << [channel, error] }
      receive_message('0{"pingInterval":120000}')
      @client.subscribe(:first) {}
      wait_for_subscription_writes(@client.websocket_client)

      connection = @client.websocket_client.instance_variable_get(:@connection)
      monitor = connection.instance_variable_get(:@monitor)
      failed = Queue.new
      allow(Thread).to receive(:new).and_wrap_original do |create, *args, &work|
        if Thread.current.equal?(monitor) && !failed.closed?
          failed.close
          raise ThreadError, 'cannot start callback worker'
        end
        create.call(*args, &work)
      end
      @session_time += 10_000
      failed.pop(timeout: 5)
      expect(failed).to be_closed
      expect(monitor).to be_alive

      @client.subscribe(:second) {}
      wait_for_subscription_writes(@client.websocket_client)
      @session_time += 10_000
      expect(notifications.pop(timeout: 5)).to eq([:second, 'Timed out waiting for subscription acknowledgment'])

      socket.close
      expect(@reconnected.pop(timeout: 5)).to be(true)
      expect { @client.shutdown }.not_to raise_error
    end

    it 'ignores a setup packet received at the deadline before the monitor runs' do
      allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
      @client = Bitflyer.realtime_client
      @client.ready = -> { notifications << :ready }
      @client.ticker_btc_jpy = ->(_event) {}
      @session_time = 10_000

      receive_message('0{}')

      expect(socket).not_to have_received(:send)
      expect(notifications).to be_empty
      expect(@client.websocket_client.instance_variable_get(:@protocol).session_expired?(socket)).to be(true)
      expect(socket).to have_received(:close).once
    end

    { 'success' => '[null]', 'rejection' => '[{"message":"denied"}]' }.each do |result, response|
      it "ignores an authentication #{result} received at the deadline before the monitor runs" do
        allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
        @client = Bitflyer.realtime_client('key', 'secret')
        @client.ready = -> { notifications << :ready }
        @client.disconnected = ->(_error) { notifications << :disconnected }
        @client.child_order_events = ->(_event) {}
        @session_time = 9_000
        receive_message('0{}')
        @session_time = 19_000

        receive_message("430#{response}")

        expect(socket).not_to have_received(:send).with(start_with('421["subscribe",'))
        expect(notifications).to be_empty
        expect(@client.websocket_client.instance_variable_get(:@protocol).session_expired?(socket)).to be(true)
        expect(socket).to have_received(:close).once
      end
    end

    it 'waits for a valid setup packet before starting authentication' do
      allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
      @client = Bitflyer.realtime_client('key', 'secret')
      @client.child_order_events = ->(_event) {}
      session = @client.websocket_client
      @session_time = 9_000

      [
        '0"pingInterval"',
        '0[]',
        '0{"\pingInterval":123}',
        '0{"sid":"\uDC00","pingInterval":500}',
        '0{"extra":[{"\uDC00":1}]}',
        '0{/*bad*/"pingInterval":500}',
        "0{//bad\n\"pingInterval\":500}",
        '0{"pingInterval":"invalid"}',
        '0{"pingInterval":0.5}',
        '0{"pingInterval":1e999}',
        '0{"pingInterval":1000,"pingTimeout":null}',
        '0{"pingTimeout":-1}',
        '0{"pingInterval":120001}',
        '0{"pingTimeout":60001}'
      ].each do |frame|
        receive_message(frame)
        expect(socket).not_to have_received(:queue_text)
        expect(session.ping_interval).to be_nil
        expect(session.ping_timeout).to be_nil
      end

      receive_message('0{"sid":"//session/*id*/\uD83D\uDE00","pingInterval":1000.9}')
      expect(socket).to have_received(:queue_text).with(start_with('420["auth",')).once
      expect(session.ping_interval).to eq(1000)
      expect(session.ping_timeout).to eq(60_000)

      receive_message('430[null]')
      expect(socket).to have_received(:send).with('421["subscribe","child_order_events"]').once
    end

    ['0"pingInterval"', '0{"sid":"\uDC00"}', '0{"pingInterval":120001}', '0{"pingTimeout":60001}'].each do |frame|
      it "retries an open socket that sends #{frame}" do
        @client = Bitflyer.realtime_client
        @client.ready = -> { notifications << :ready }
        @session_time = 9_000
        receive_message(frame)
        expect(socket).not_to have_received(:send)
        expect(notifications).to be_empty
        @session_time = 10_000

        Timeout.timeout(5) { @reconnected.pop }
        expect(socket).to have_received(:close).once
        expect(socket).to have_received(:connect).once
        expect(replacement).to have_received(:connect).once
        expect(notifications).to be_empty

        receive_message('0{"pingInterval":1000}')
        expect(notifications.pop(timeout: 5)).to eq(:ready)
        @session_time += 10_000
        Timeout.timeout(5) { pongs.pop }
        expect(socket).to have_received(:close).once
        expect(replacement).not_to have_received(:close)
      end
    end

    it 'retries when authentication stays queued despite a current heartbeat' do
      allow(socket).to receive(:queue_text)
      @client = Bitflyer.realtime_client('key', 'secret')
      @client.ready = -> { notifications << :ready }
      @session_time = 9_000
      receive_message('0{"pingInterval":1000,"pingTimeout":1000}')

      @session_time = 10_000
      Timeout.timeout(5) { pongs.pop }
      @session_time = 18_000
      Timeout.timeout(5) { pongs.pop }
      receive_message('0{"pingInterval":1000,"pingTimeout":1000}')
      @session_time = 19_000
      Timeout.timeout(5) { @reconnected.pop }

      expect(socket).to have_received(:close).once
      expect(socket).to have_received(:connect).once
      expect(replacement).to have_received(:connect).once
      expect(notifications).to be_empty

      receive_message('0{"pingInterval":1000}')
      receive_message('430[null]')
      expect(notifications.pop(timeout: 5)).to eq(:ready)
      @session_time += 10_000
      Timeout.timeout(5) { pongs.pop }
      expect(socket).to have_received(:close).once
      expect(replacement).not_to have_received(:close)
    end
  end

  it 'waits for authentication before replaying private subscriptions' do
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    @attempts = [SocketError.new('DNS lookup failed'), nil]
    @client = Bitflyer.realtime_client('key', 'secret')
    @client.child_order_events = ->(_event) {}
    @client.websocket_client.reconnect

    receive_message('0{}')
    expect(socket).not_to have_received(:send).with('421["subscribe","child_order_events"]')

    receive_message('430[null]')
    expect(socket).to have_received(:send).with('421["subscribe","child_order_events"]').once

    notifications = Queue.new
    @client.ready = -> { notifications << :ready }
    expect(notifications).to be_empty
    receive_message('431[null]')
    expect(notifications.pop(timeout: 5)).to eq(:ready)
  end

  it 'stops retrying and leaves queued subscriptions unsent when authentication is rejected' do
    @attempts = [SocketError.new('DNS lookup failed'), nil]
    @reconnected = Queue.new
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring).and_wrap_original do |start|
      @monitor = start.call
    end
    @client = Bitflyer.realtime_client('key', 'secret')
    @client.child_order_events = ->(_event) {}
    Timeout.timeout(5) { @reconnected.pop }
    errors = Queue.new
    notifications = []
    callback = ->(error) { errors << error }
    @client.disconnected = callback
    allow(socket).to receive(:close) do
      allow(socket).to receive_messages(open?: false, reconnectable?: true)
      handlers.fetch(:close).call(nil)
    end

    receive_message('0{}')
    receive_message('430[{"message":"Invalid API key"}]')
    @client.ready = -> { notifications << :ready }
    @client.disconnected = callback

    expect(@monitor.join(5)).to eq(@monitor)
    expect(socket).to have_received(:close).once
    expect(socket).not_to have_received(:send).with('421["subscribe","child_order_events"]')
    expect(socket).to have_received(:connect).twice
    expect(notifications).to be_empty
    expect(errors.pop(timeout: 5)&.message).to eq('Authentication failed: [{"message":"Invalid API key"}]')
    expect(errors).to be_empty
  end

  it 'delivers the original authentication error when a callback is registered after construction' do
    allow(socket).to receive(:connect) do
      handlers.fetch(:open).call
      receive_message('0{}')
      receive_message('430[{"message":"Invalid API key"}]')
    end
    @client = Bitflyer.realtime_client('key', 'secret')
    errors = []
    callback = ->(error) { errors << error }

    @client.ready = -> { raise 'Authentication rejection must not signal readiness' }
    expect(socket).to have_received(:close).once
    @client.disconnected = nil
    @client.disconnected = callback
    @client.disconnected = callback

    expect(errors).to contain_exactly(an_instance_of(RuntimeError).and(
      have_attributes(message: 'Authentication failed: [{"message":"Invalid API key"}]')
    ))
  end

  %i[before after].each do |registration|
    it "redacts a re-raised authentication error when registering #{registration} rejection" do
      @attempts = [nil]
      @client = Bitflyer.realtime_client('key', 'secret')
      response = '[{"message":"dummy-private-value"}]'
      deliveries = Queue.new
      callback = lambda do |error|
        deliveries << [error, Thread.current]
        raise error
      end

      expect do
        @client.disconnected = callback if registration == :before
        receive_message('0{}')
        receive_message("430#{response}")
        @client.disconnected = callback if registration == :after

        delivery = deliveries.pop(timeout: 5)
        expect(delivery).to match([an_instance_of(RuntimeError), an_instance_of(Thread)])
        error, thread = delivery
        expect(error.message).to eq("Authentication failed: #{response}")
        expect(thread.join(5)).to equal(thread) if registration == :before
      end.to output("Realtime disconnected callback failed\n").to_stderr

      replacement = spy('replacement disconnected callback')
      @client.disconnected = replacement
      expect(replacement).not_to have_received(:call)
    end
  end

  it 'delivers an authentication error once when registration overlaps rejection' do
    @attempts = [nil]
    @client = Bitflyer.realtime_client('key', 'secret')
    receive_message('0{}')
    closing = Queue.new
    finish_close = Queue.new
    allow(socket).to receive(:close) do
      closing << true
      finish_close.pop
      handlers.fetch(:close).call(nil)
    end
    errors = Queue.new
    callback = ->(error) { errors << error }
    rejection = Thread.new { receive_message('430[{"message":"Invalid API key"}]') }

    begin
      Timeout.timeout(5) { closing.pop }
      @client.disconnected = callback
      expect(errors).to be_empty
    ensure
      finish_close << true
      rejection.join
      allow(socket).to receive(:close).and_return(nil)
    end
    @client.disconnected = callback

    expect(errors.pop(timeout: 5)&.message).to eq('Authentication failed: [{"message":"Invalid API key"}]')
    expect(errors).to be_empty
  end
end

describe Bitflyer::Realtime::WebSocketClient, 'when replacing a socket' do
  include RealtimeTransports
  let(:original_socket) { instance_double(Bitflyer::Realtime::Transport, thread: nil, reconnectable?: false) }
  let(:replacement_socket) { instance_double(Bitflyer::Realtime::Transport, thread: nil) }
  let(:handlers) { Hash.new { |sockets, transport| sockets[transport] = {} } }

  before do
    [original_socket, replacement_socket].each do |socket|
      allow(socket).to receive(:connect)
      allow(socket).to receive(:send) do |_, after_write: nil|
        after_write&.call
        true
      end
      capture_lifecycle(socket, handlers[socket])
    end
    stub_transports(original_socket, replacement_socket)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    @heartbeat_time = 10_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @heartbeat_time }
  end

  it 'waits for setup before checking the replacement socket heartbeat' do
    client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    setup = Struct.new(:data).new('0{"pingInterval":1000,"pingTimeout":1000}')
    handlers.fetch(original_socket).fetch(:message).call(setup)

    @heartbeat_time += 1_000
    client.send_ping
    @heartbeat_time += 1_000
    expect(original_socket).to receive(:close)
    client.wait_pong

    allow(original_socket).to receive(:reconnectable?).and_return(true)
    client.reconnect
    expect(replacement_socket).not_to receive(:send)
    expect(replacement_socket).not_to receive(:close)
    client.wait_pong
    client.send_ping

    handlers.fetch(original_socket).fetch(:message).call(setup)
    handlers.fetch(original_socket).fetch(:message).call(Struct.new(:data).new('3'))
    expect(client.ping_interval).to be_nil
    expect(client.ping_timeout).to be_nil
    expect(client.last_ping_at).to be_nil
    expect(client.last_pong_at).to be_nil
  end

  it 'closes the replacement socket when its own heartbeat times out after setup' do
    client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    allow(original_socket).to receive(:reconnectable?).and_return(true)
    client.reconnect
    setup = Struct.new(:data).new('0{"pingInterval":1000,"pingTimeout":1000}')
    handlers.fetch(replacement_socket).fetch(:message).call(setup)

    @heartbeat_time += 1_000
    client.send_ping
    @heartbeat_time += 1_000
    expect(replacement_socket).to receive(:close)
    client.wait_pong
  end

  it 'cancels a queued ping when its socket is replaced before the write starts' do
    client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    handlers.fetch(original_socket).fetch(:message).call(Struct.new(:data).new('0{"pingInterval":1000,"pingTimeout":1000}'))
    expect(original_socket).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, &before_write|
      allow(original_socket).to receive(:reconnectable?).and_return(true)
      client.reconnect
      expect(before_write.call).to be(false)
      false
    end

    @heartbeat_time += 1_000
    client.send_ping
  end

  it 'ignores a successful ping write from a replaced socket' do
    started = Queue.new
    release = Queue.new
    allow(Time).to receive(:now) { Time.at(@heartbeat_time / 1_000) }
    allow(original_socket).to receive(:open?).and_return(true)
    allow(original_socket).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
      before_write.call
      started << true
      release.pop
      after_write.call
      true
    end
    client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    setup = Struct.new(:data).new('0{"pingInterval":1000,"pingTimeout":1000}')
    handlers.fetch(original_socket).fetch(:message).call(setup)
    @heartbeat_time += 1_000
    ping = Timeout.timeout(5) { client.__send__(:poll_transport) }
    expect(started.pop(timeout: 5)).to be(true)

    allow(original_socket).to receive(:reconnectable?).and_return(true)
    client.reconnect
    handlers.fetch(replacement_socket).fetch(:message).call(setup)
    @heartbeat_time += 1_000
    client.send_ping
    @heartbeat_time += 1_000
    release << true
    expect(ping.join(5)).to eq(ping)
    expect(client.last_ping_at).to eq(12)
    expect(replacement_socket).to receive(:close)
    client.wait_pong
  ensure
    release << true
    ping&.join(5)
  end

  it 'keeps the replacement heartbeat deadline when an old pong is already being dispatched' do
    allow(Time).to receive(:now) { Time.at(@heartbeat_time / 1_000) }
    allow(replacement_socket).to receive(:close)
    client = described_class.new(host: 'wss://example.test', key: nil, secret: nil)
    setup = Struct.new(:data).new('0{"pingInterval":1000,"pingTimeout":1000}')
    payload = double('pong frame')
    allow(payload).to receive(:data) do
      allow(original_socket).to receive(:reconnectable?).and_return(true)
      client.reconnect
      handlers.fetch(replacement_socket).fetch(:message).call(setup)
      @heartbeat_time += 1_000
      client.send_ping
      '3'
    end

    handlers.fetch(original_socket).fetch(:message).call(payload)

    expect(client.last_pong_at).to eq(10)
    @heartbeat_time += 999
    client.wait_pong
    expect(replacement_socket).not_to have_received(:close)

    @heartbeat_time += 1
    client.wait_pong
    expect(replacement_socket).to have_received(:close).once
  end
end

RSpec.describe Bitflyer::Realtime::WebSocketClient do
  include RealtimeTransports
  subject(:client) { described_class.new(host: 'wss://example.test', key: key, secret: secret) }

  let(:socket) do
    instance_double(Bitflyer::Realtime::Transport, thread: nil, send: true, queue_text: nil, close: nil,
                    connect: nil, open?: true)
  end
  let(:key) { nil }
  let(:secret) { nil }

  let(:setup_json) { '{"pingInterval":1500,"pingTimeout":750}' }

  before do
    @heartbeat_time = 10_000
    @wall_time = Time.at(1_000)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @heartbeat_time }
    allow(Time).to receive(:now) { @wall_time }
    stub_transports(socket)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    allow(socket).to receive(:send) do |_, after_write: nil|
      after_write&.call
      true
    end
    client.setup_by_response(json: setup_json)
  end

  it 'sends a ping at each elapsed interval after the previous pong' do
    @wall_time += 60
    @heartbeat_time += 1_499
    client.send_ping
    expect(socket).not_to have_received(:send)

    @wall_time -= 160
    @heartbeat_time += 1
    client.send_ping
    client.send_ping
    expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).once

    client.receive_pong
    @heartbeat_time += 1_500
    client.send_ping
    expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).twice
  end

  context 'with the maximum heartbeat settings' do
    let(:setup_json) { '{"pingInterval":120000,"pingTimeout":60000}' }

    it 'closes a stalled socket at the heartbeat bound with both maximum settings' do
      @heartbeat_time += 120_000
      ping = client.__send__(:poll_transport)
      expect(ping.join(5)).to eq(ping)
      expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).once

      @heartbeat_time += 59_999
      client.__send__(:poll_transport)
      expect(socket).not_to have_received(:close)

      @heartbeat_time += 1
      client.__send__(:poll_transport)
      expect(socket).to have_received(:close).once
    end
  end

  it 'ignores a pong while waiting for the writer and starts the timeout after the write' do
    started = Queue.new
    release = Queue.new
    allow(socket).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
      started << true
      release.pop
      before_write.call
      after_write.call
      true
    end
    @wall_time += 60
    @heartbeat_time += 2_250
    ping = Timeout.timeout(5) { client.__send__(:poll_transport) }
    expect(started.pop(timeout: 5)).to be(true)

    client.receive_pong
    @heartbeat_time += 750
    expect(client.__send__(:poll_transport)).to be_nil
    expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).once
    expect(socket).not_to have_received(:close)
    release << true
    expect(ping.join(5)).to eq(ping)

    @wall_time -= 160
    @heartbeat_time += 749
    client.__send__(:poll_transport)&.join(5)
    expect(socket).not_to have_received(:close)

    @heartbeat_time += 1
    client.__send__(:poll_transport)&.join(5)
    expect(socket).to have_received(:close).once
  ensure
    release << true
    ping&.join(5)
  end

  it 'keeps the connection open when a delayed ping receives its pong before the deadline' do
    @heartbeat_time += 2_250
    client.__send__(:poll_transport)&.join(5)
    @heartbeat_time += 749
    @wall_time += 1
    client.handle_message(payload: Struct.new(:data).new('3'), socket: socket)
    expect(client.last_pong_at).to eq(1_001)

    @heartbeat_time += 1
    client.__send__(:poll_transport)&.join(5)
    expect(socket).not_to have_received(:close)
    expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).once
  end

  it 'does not start a pong timeout when a ping write fails' do
    allow(socket).to receive(:send).with('2', after_write: kind_of(Proc)).and_return(false)
    @heartbeat_time += 1_500
    client.send_ping

    @heartbeat_time += 750
    client.wait_pong
    expect(socket).not_to have_received(:close)
    expect(client.last_ping_at).to eq(1_000)
  end

  { 'at' => 750, 'after' => 751 }.each do |timing, elapsed|
    it "closes the connection when a pong arrives #{timing} the deadline before the next poll" do
      @heartbeat_time += 1_500
      client.__send__(:poll_transport)&.join(5)
      @heartbeat_time += elapsed
      @wall_time += 1
      client.handle_message(payload: Struct.new(:data).new('3'), socket: socket)

      client.__send__(:poll_transport)&.join(5)
      expect(socket).to have_received(:close).once
      expect(client.last_pong_at).to eq(1_000)
    end
  end

  it 'accepts a pong dispatched before the ping write returns' do
    allow(socket).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
      before_write.call
      client.receive_pong
      after_write.call
      true
    end
    @heartbeat_time += 1_500
    client.send_ping

    @heartbeat_time += 750
    client.wait_pong
    expect(socket).not_to have_received(:close)
  end

  it 'exposes handshake, ping, and pong timestamps in Unix seconds' do
    expect(client.last_ping_at).to eq(1_000)
    expect(client.last_pong_at).to eq(1_000)

    @wall_time = Time.at(900, 500_000)
    @heartbeat_time += 1_500
    client.send_ping
    expect(client.last_ping_at).to eq(900)

    @wall_time += 200
    client.receive_pong
    expect(client.last_pong_at).to eq(1_100)
  end

  it 'uses a Unix-second ping timestamp write when scheduling the next ping' do
    client.last_ping_at = client.last_pong_at = 999
    expect(client.last_ping_at).to eq(999)
    expect(client.last_pong_at).to eq(999)

    @wall_time += 60
    @heartbeat_time += 499
    client.send_ping
    client.wait_pong
    expect(socket).not_to have_received(:send)
    expect(socket).not_to have_received(:close)

    @heartbeat_time += 1
    client.send_ping
    expect(socket).to have_received(:send).with('2', after_write: kind_of(Proc)).once

    @wall_time -= 160
    @heartbeat_time += 750
    client.wait_pong
    expect(socket).to have_received(:close).once
  end

  it 'does not send a ping when the last ping timestamp is set to nil' do
    client.last_ping_at = client.last_pong_at = nil
    expect(client.last_ping_at).to be_nil
    expect(client.last_pong_at).to be_nil

    @heartbeat_time += 3_000
    client.send_ping
    client.wait_pong
    expect(socket).not_to have_received(:send)
    expect(socket).not_to have_received(:close)
  end

  context 'with credentials' do
    let(:key) { 'key' }
    let(:secret) { 'secret' }

    it 'uses Unix seconds for the authentication timestamp' do
      expect(socket).to have_received(:queue_text).with(start_with('420')) do |frame|
        event, params = JSON.parse(frame.delete_prefix('420'))
        expect(event).to eq('auth')
        expect(params.fetch('timestamp')).to eq(1_000)
      end
    end
  end
end

RSpec.describe Bitflyer::Realtime::WebSocketClient do
  include RealtimeTransports
  include SubscriptionWrites

  let(:transport) do
    instance_double(Bitflyer::Realtime::Transport, send: nil, queue_text: nil, closed?: false, reconnectable?: false,
                    close_for_shutdown: nil)
  end
  let(:handlers) { {} }
  let(:ready_notifications) { Queue.new }
  let(:failure_notifications) { Queue.new }
  let(:ready) do
    spy('ready callback').tap { |callback| allow(callback).to receive(:call) { ready_notifications << true } }
  end
  let(:subscription_failed) do
    spy('subscription failure callback').tap do |callback|
      allow(callback).to receive(:call) { |*args| failure_notifications << args }
    end
  end
  let(:key) { nil }
  let(:secret) { nil }

  before do
    stub_transport(transport, handlers)
    stub_transports(transport)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
  end

  def stub_transport(socket, events)
    allow(socket).to receive(:queue_text).and_yield
    allow(socket).to receive(:send) { |_frame, &before_write| before_write ? before_write.call : true }
    allow(socket).to receive(:thread).and_return(nil)
    capture_lifecycle(socket, events)
    allow(socket).to receive(:connect) { events.fetch(:open).call }
    allow(socket).to receive(:close_for_shutdown)
  end

  def receive_frame(frame, events = handlers)
    events.fetch(:message).call(double(data: frame))
  end

  def realtime_client
    @client = Bitflyer.realtime_client(key, secret).tap do |client|
      client.ready = ready
      client.subscription_failed = subscription_failed
    end
  end

  after { @client&.shutdown }

  [10_000, 10_001].each do |elapsed|
    it "closes on a setup acknowledgment at #{elapsed} ms before polling and becomes ready after replay" do
      now = 100_000
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
      @client = Bitflyer.realtime_client
      @client.ticker_btc_jpy = ->(_message) {}
      @client.executions_btc_jpy = ->(_message) {}
      receive_frame('0{}')
      receive_frame('431[null]')

      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      expect(transport).to receive(:close) do
        allow(transport).to receive(:closed?).and_return(true)
        handlers.fetch(:close).call(nil)
        allow(transport).to receive(:reconnectable?).and_return(true)
      end

      now += elapsed
      receive_frame('432[null]')
      @client.ready = ready
      expect(ready).not_to have_received(:call)

      @client.websocket_client.reconnect
      receive_frame('0{}', replacement_handlers)
      expect(replacement).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
      expect(replacement).to have_received(:send).with('422["subscribe","lightning_executions_BTC_JPY"]').once

      now += 9_999
      receive_frame('431[null]', replacement_handlers)
      expect(ready).not_to have_received(:call)
      receive_frame('432[null]', replacement_handlers)
      receive_frame('432[null]', replacement_handlers)
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
    end
  end

  it 'checks deadlines after ping worker startup fails, retries and reconnects on pong timeout' do
    websocket = realtime_client.websocket_client
    connection = websocket.instance_variable_get(:@connection)
    subscriptions = websocket.instance_variable_get(:@subscriptions)
    allow(websocket).to receive(:wait_pong).and_call_original
    allow(subscriptions).to receive(:expire).and_call_original
    allow(transport).to receive(:open?).and_return(true)
    receive_frame('0{"pingInterval":1,"pingTimeout":0}')
    websocket.last_ping_at = Time.now.to_i - 1

    replacement = instance_double(Bitflyer::Realtime::Transport, closed?: false, reconnectable?: false)
    stub_transport(replacement, {})
    stub_transports(replacement)
    allow(transport).to receive(:close) do
      handlers.fetch(:close).call(nil)
      allow(transport).to receive_messages(open?: false, reconnectable?: true)
    end
    allow(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
      before_write.call
      after_write.call
      true
    end

    workers = class_double(Thread)
    stub_const('Bitflyer::Realtime::Heartbeat::Thread', workers)
    expect(workers).to receive(:new).ordered.and_raise(ThreadError, 'cannot start ping thread')
    expect(workers).to receive(:new).ordered do |&write|
      expect(websocket).to have_received(:wait_pong).once
      expect(subscriptions).to have_received(:expire).with(transport).once
      Thread.new(&write).join(5)
    end

    ticks = %i[failed_ping retry_and_timeout reconnect]
    allow(connection.instance_variable_get(:@monitor_wakeup)).to receive(:wait)
    allow(connection).to receive(:wait_for_monitor_tick).and_wrap_original do |wait|
      wait.call if ticks.shift
    end
    allow(connection).to receive(:start_monitoring).and_call_original
    expect(connection.start_monitoring.join(5)).to be_a(Thread)

    expect(transport).to have_received(:send).with('2', after_write: kind_of(Proc)).once
    expect(websocket.websocket_client).to equal(replacement)
    expect { websocket.shutdown }.not_to raise_error
  end

  shared_examples 'setup subscription recovery' do
    it 'closes immediately and replays each channel once when the setup writer cannot start' do
      client = realtime_client
      websocket = client.websocket_client
      book = client.order_book(product_code: 'BTC_JPY')
      channel = key ? :child_order_events : :lightning_ticker_BTC_JPY
      callback = ->(_message) {}
      client.subscribe(channel, &callback)
      allow(transport).to receive(:close) { handlers.fetch(:close).call(nil) }
      receive_frame('0{}') if key
      allow(Thread).to receive(:new) do
        allow(Thread).to receive(:new).and_call_original
        raise ThreadError, 'cannot start writer'
      end
      receive_frame(key ? '430[null]' : '0{}')

      expect(transport).to have_received(:close).once
      expect(transport).not_to have_received(:send)
      expect(ready).not_to have_received(:call)
      expect(websocket.channel_callbacks.fetch(channel)).to equal(callback)

      replacement = instance_double(Bitflyer::Realtime::Transport, closed?: false)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      allow(transport).to receive(:reconnectable?).and_return(true)
      websocket.reconnect
      receive_frame('0{}', replacement_handlers)
      receive_frame('430[null]', replacement_handlers) if key

      expect(replacement).to have_received(:send).exactly(3).times
      channels = %i[lightning_board_BTC_JPY lightning_board_snapshot_BTC_JPY] << channel
      channels.each_with_index do |name, index|
        expect(replacement).to have_received(:send).with(%(42#{index + 1}["subscribe","#{name}"])).once
        expect(ready).not_to have_received(:call)
        receive_frame("43#{index + 1}[null]", replacement_handlers)
      end
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
      expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)
    end

    it 'reconnects despite fresh pongs and notifies readiness once after replay' do
      now = 100_000
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
      client = realtime_client
      websocket = client.websocket_client
      client.ticker_btc_jpy = ->(_message) {}
      client.executions_btc_jpy = ->(_message) {}
      receive_frame('0{"pingInterval":1000,"pingTimeout":2000}')
      receive_frame('430[null]') if key
      receive_frame('431[null]')

      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, queue_text: nil, closed?: false)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      allow(transport).to receive(:open?) { !transport.closed? }
      allow(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
        before_write.call
        receive_frame('3')
        after_write.call
        true
      end
      expect(transport).to receive(:close) do
        expect(now).to eq(110_000)
        receive_frame('432[null]')
        allow(transport).to receive(:closed?).and_return(true)
        handlers.fetch(:close).call(nil)
        allow(transport).to receive(:reconnectable?).and_return(true)
      end

      ticks = [109_999, 110_000, 111_000]
      connection = websocket.instance_variable_get(:@connection)
      allow(connection.instance_variable_get(:@monitor_wakeup)).to receive(:wait) { now = ticks.shift }
      allow(connection).to receive(:wait_for_monitor_tick).and_wrap_original do |wait|
        wait.call unless ticks.empty?
      end
      allow(connection).to receive(:start_monitoring).and_call_original
      expect(connection.start_monitoring.join(5)).to be_a(Thread)
      expect(transport).to have_received(:send).with('2', after_write: kind_of(Proc)).once
      expect(websocket.websocket_client).to equal(replacement)
      expect(ready).not_to have_received(:call)

      receive_frame('0{}', replacement_handlers)
      receive_frame('430[null]', replacement_handlers) if key
      expect(replacement).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
      expect(replacement).to have_received(:send).with('422["subscribe","lightning_executions_BTC_JPY"]').once
      receive_frame('432[null]', replacement_handlers)
      expect(ready).not_to have_received(:call)
      receive_frame('431[null]', replacement_handlers)
      receive_frame('431[null]', replacement_handlers)
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
    end
  end

  include_examples 'setup subscription recovery'

  it 'accepts a corrected setup rejection after malformed Unicode' do
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')

    receive_frame('431["\uDC00"]')
    receive_frame('431["Refusé \uD83D\uDEAB"]')

    expect(failure_notifications.pop(timeout: 5)).to eq([:lightning_ticker_BTC_JPY, 'Refusé 🚫'])
    expect(subscription_failed).to have_received(:call).once
    expect(ready_notifications).to be_empty
  end

  it 'waits for every subscription acknowledgment and ignores duplicates and unknown IDs' do
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    client.executions_btc_jpy = ->(_message) {}

    receive_frame('0{}')
    expect(transport).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]')
    expect(transport).to have_received(:send).with('422["subscribe","lightning_executions_BTC_JPY"]')
    expect(ready).not_to have_received(:call)

    receive_frame('432[null]')
    receive_frame('432[null]')
    receive_frame('439[null]')
    expect(ready).not_to have_received(:call)

    receive_frame('431[]')
    receive_frame('431[]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once
  end

  %i[before after].each do |timing|
    it "contains ready callback errors when registered #{timing} setup and signals readiness on reconnect" do
      client = @client = Bitflyer.realtime_client
      events = Queue.new
      client.ticker_btc_jpy = ->(message) { events << message }
      failing = lambda do
        events << Thread.current
        raise 'Sensitive callback details'
      end
      receive_frame('0{}')
      dispatcher = Bitflyer::Realtime::CallbackDispatcher
      dispatcher.instance_variable_get(:@diagnostic_worker)&.join(5)

      expect do
        client.ready = failing if timing == :before
        receive_frame('431[null]')
        if timing == :after
          client.ready = failing
          expect(events.pop(true)).to equal(Thread.current)
        else
          expect(events.pop(timeout: 5)).to be_a(Thread)
        end
        client.ready = ready
        receive_frame('42["lightning_ticker_BTC_JPY",1]')
        expect(events.pop(timeout: 5)).to eq(1)
        dispatcher.instance_variable_get(:@diagnostic_worker)&.join(5)
      end.to output("Realtime callback failed\n").to_stdout.and output('').to_stderr
      expect(ready).not_to have_received(:call)

      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      allow(transport).to receive_messages(closed?: true, reconnectable?: true)
      handlers.fetch(:close).call(nil)
      client.websocket_client.reconnect
      receive_frame('0{}', replacement_handlers)
      receive_frame('431[null]', replacement_handlers)
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
    end
  end

  it 'handles runtime acknowledgments without scanning pending IDs before or after ready registration' do
    client = @client = Bitflyer.realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')
    receive_frame('431[null]')

    10.times { |index| client.subscribe("runtime_#{index}") { |_message| } }
    wait_for_subscription_writes(client.websocket_client)
    pending = client.websocket_client.instance_variable_get(:@subscriptions).instance_variable_get(:@registry)
                    .instance_variable_get(:@pending).instance_variable_get(:@by_id)
    expect(pending).not_to receive(:each_key)

    (2..6).each { |id| receive_frame("43#{id}[null]") }
    client.ready = ready
    expect(ready).to have_received(:call).once

    (7..11).each { |id| receive_frame("43#{id}[null]") }
    expect(pending).to be_empty
    expect(ready).to have_received(:call).once
  end

  it 'replaces a pending subscription callback without sending another request' do
    client = realtime_client
    original_callback = spy('original callback')
    events = Queue.new
    client.ticker_btc_jpy = ->(message) { original_callback.call(message) }
    receive_frame('0{}')

    client.ticker_btc_jpy = ->(message) { events << message }
    expect(transport).to have_received(:send).with(/"subscribe","lightning_ticker_BTC_JPY"/).once

    receive_frame('431[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    receive_frame('42["lightning_ticker_BTC_JPY",1]')
    expect(events.pop(timeout: 5)).to eq(1)
    expect(original_callback).not_to have_received(:call)
  end

  it 'exposes frozen channel snapshots and sends changes through the subscription methods' do
    client = realtime_client
    websocket = client.websocket_client
    channel = :lightning_ticker_BTC_JPY
    callback = ->(_message) {}
    expect(websocket).not_to respond_to(:channel_names=)
    expect(websocket).not_to respond_to(:channel_callbacks=)

    client.ticker_btc_jpy = callback
    names = websocket.channel_names
    callbacks = websocket.channel_callbacks
    expect(names).to eq([channel]).and be_frozen
    expect(callbacks).to eq(channel => callback).and be_frozen
    expect { names << :another }.to raise_error(FrozenError)
    expect { callbacks.delete(channel) }.to raise_error(FrozenError)

    receive_frame('0{}')
    expect(transport).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
    client.unsubscribe(channel)
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_ticker_BTC_JPY"]').once
    expect(websocket.channel_names).to be_empty
    expect(websocket.channel_callbacks).to be_empty
    expect(names).to eq([channel])
    expect(callbacks).to eq(channel => callback)
  end

  it 'includes nil callbacks for channels subscribed without a block through either client' do
    client = realtime_client
    websocket = client.websocket_client
    ticker = :lightning_ticker_BTC_JPY
    board = :lightning_board_BTC_JPY
    executions = :lightning_executions_BTC_JPY
    callback = ->(_message) {}

    client.subscribe(ticker.to_s)
    websocket.subscribe(channel_name: board)
    client.subscribe(executions, &callback)

    callbacks = websocket.channel_callbacks
    pairs = [[ticker, nil], [board, nil], [executions, callback]]
    expect(callbacks.fetch(ticker)).to be_nil
    expect(callbacks.fetch(board, callback)).to be_nil
    expect(callbacks.fetch(:missing, callback)).to equal(callback)
    expect(callbacks.values).to eq([nil, nil, callback])
    expect(callbacks.each.to_a).to eq(pairs)
    expect(callbacks.each_pair.to_a).to eq(pairs)
    expect(callbacks.map { |pair| pair }).to eq(pairs)
  end

  it 'keeps order book channels registered after removing a user callback' do
    client = realtime_client
    websocket = client.websocket_client
    client.order_book(product_code: 'BTC_JPY')
    client.board_btc_jpy = ->(_message) {}
    client.unsubscribe(:lightning_board_BTC_JPY)

    expect(websocket.channel_names).to eq(%i[lightning_board_BTC_JPY lightning_board_snapshot_BTC_JPY])
    expect(websocket.channel_callbacks).to be_empty
    receive_frame('0{}')
    expect(transport).to have_received(:send).with('421["subscribe","lightning_board_BTC_JPY"]').once
    expect(transport).to have_received(:send).with('422["subscribe","lightning_board_snapshot_BTC_JPY"]').once
  end

  it 'reports a private setup rejection while public replay is blocked off the reader' do
    writes = Queue.new
    resume = Queue.new
    client = realtime_client
    client.child_order_events = ->(_message) {}
    client.ticker_btc_jpy = ->(_message) {}
    allow(transport).to receive(:thread).and_return(Thread.current)
    allow(transport).to receive(:send) do |frame, &before_write|
      writes << [Thread.current, frame]
      resume.pop(timeout: 5)
      before_write.call
    end

    receive_frame('0{}')

    writer, frame = writes.pop(timeout: 5)
    expect(writer).to be_a(Thread)
    expect(writer).not_to equal(Thread.current)
    expect(frame).to eq('421["subscribe","lightning_ticker_BTC_JPY"]')
    expect(failure_notifications.pop(timeout: 5))
      .to eq([:child_order_events, 'Private subscriptions require authentication'])
    expect(ready).not_to have_received(:call)

    resume.close
    expect(writer.join(5)).to eq(writer)
    expect(transport).to have_received(:send).once
    receive_frame('431[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  ensure
    resume&.close
    writer&.join(5)
  end

  it 'closes the connection after a background setup write fails and replays the subscription on reconnect' do
    disconnected = Queue.new
    client = realtime_client
    client.disconnected = ->(_error) { disconnected << true }
    client.ticker_btc_jpy = ->(_message) {}
    frame = '421["subscribe","lightning_ticker_BTC_JPY"]'
    allow(transport).to receive(:thread).and_return(Thread.current)
    allow(transport).to receive(:send).with(frame).and_raise(IOError, 'setup write failed')
    allow(transport).to receive(:close) { handlers.fetch(:close).call(nil) }

    receive_frame('0{}')

    expect(disconnected.pop(timeout: 5)).to be(true)
    expect(transport).to have_received(:close).once
    expect(ready).not_to have_received(:call)

    replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false)
    replacement_handlers = {}
    stub_transport(replacement, replacement_handlers)
    stub_transports(replacement)
    allow(transport).to receive(:reconnectable?).and_return(true)
    client.websocket_client.reconnect
    receive_frame('0{}', replacement_handlers)

    expect(replacement).to have_received(:send).with(frame).once
    expect(ready).not_to have_received(:call)
    receive_frame('431[null]', replacement_handlers)
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  end

  it 'reports a private runtime subscription failure without sending a wire command' do
    client = realtime_client
    receive_frame('0{}')
    expect(ready_notifications.pop(timeout: 5)).to be(true)

    client.subscribe('parent_order_events') { |_message| }
    expect(failure_notifications.pop(timeout: 5))
      .to eq([:parent_order_events, 'Private subscriptions require authentication'])
    client.unsubscribe('parent_order_events')

    expect(transport).not_to have_received(:send)
    expect(ready).to have_received(:call).once
  end

  it 'unsubscribes one runtime channel while retaining the others across reconnect' do
    client = @client = Bitflyer.realtime_client('key', 'secret')
    client.ready = ready
    events = Queue.new
    client.child_order_events = ->(message) { events << [:order, message] }
    receive_frame('0{}')
    receive_frame('430[null]')
    receive_frame('431[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)

    client.subscribe('lightning_ticker_SOL_JPY') { |message| events << [:ticker, message] }
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('422["subscribe","lightning_ticker_SOL_JPY"]').once
    receive_frame('432[null]')
    receive_frame('42["lightning_ticker_SOL_JPY",1]')
    expect(events.pop(timeout: 5)).to eq([:ticker, 1])

    client.unsubscribe(:lightning_ticker_SOL_JPY)
    client.unsubscribe('lightning_ticker_SOL_JPY')
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('42["unsubscribe","lightning_ticker_SOL_JPY"]').once
    receive_frame('42["lightning_ticker_SOL_JPY",2]')
    receive_frame('42["child_order_events",3]')
    expect(events.pop(timeout: 5)).to eq([:order, 3])

    next_transport = instance_double(Bitflyer::Realtime::Transport, send: nil, queue_text: nil, closed?: false)
    next_handlers = {}
    stub_transport(next_transport, next_handlers)
    allow(transport).to receive(:reconnectable?).and_return(true)
    stub_transports(next_transport)
    client.websocket_client.reconnect
    receive_frame('42["child_order_events","before setup"]', next_handlers)
    receive_frame('0{}', next_handlers)
    receive_frame('42["child_order_events","before authentication"]', next_handlers)
    receive_frame('430[null]', next_handlers)
    client.websocket_client.handle_message(payload: double(data: '431[null]'), socket: transport)
    receive_frame('42["child_order_events","before acknowledgment"]', next_handlers)
    expect(ready).to have_received(:call).once
    receive_frame('431[null]', next_handlers)
    receive_frame('42["child_order_events",4]', next_handlers)

    expect(next_transport).to have_received(:send).with('421["subscribe","child_order_events"]')
    expect(next_transport).to have_received(:queue_text).with(start_with('420["auth",')).once
    expect(next_transport).to have_received(:send).once
    expect(events.pop(timeout: 5)).to eq([:order, 4])
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).twice
  end

  [10_000, 10_001].each do |elapsed|
    it "closes when the last pending setup subscription is canceled at #{elapsed} ms and replays the remaining channel" do
      now = 100_000
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
      client = @client = Bitflyer.realtime_client
      client.ticker_btc_jpy = ->(_message) {}
      client.executions_btc_jpy = ->(_message) {}
      receive_frame('0{}')
      receive_frame('431[null]')

      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      expect(transport).to receive(:close) do
        client.ready = ready
        expect(ready).not_to have_received(:call)
        allow(transport).to receive(:closed?).and_return(true)
        handlers.fetch(:close).call(nil)
        allow(transport).to receive(:reconnectable?).and_return(true)
      end

      now += elapsed
      client.unsubscribe(:lightning_executions_BTC_JPY)
      expect(transport).not_to have_received(:send).with(/"unsubscribe"/)
      expect(ready).not_to have_received(:call)

      client.websocket_client.reconnect
      receive_frame('0{}', replacement_handlers)
      expect(replacement).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once
      expect(replacement).not_to have_received(:send).with(/lightning_executions_BTC_JPY/)
      receive_frame('431[null]', replacement_handlers)
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
    end
  end

  it 'completes setup on cancellation just before the deadline and reports a runtime rejection once' do
    now = 100_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')

    now += 9_999
    client.unsubscribe('lightning_ticker_BTC_JPY')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once
    client.subscribe('lightning_ticker_BTC_JPY') { |_message| }
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('422["subscribe","lightning_ticker_BTC_JPY"]')

    receive_frame('431["stale rejection"]')
    receive_frame('432["rejected"]')
    receive_frame('432["rejected"]')
    expect(failure_notifications.pop(timeout: 5)).to eq([:lightning_ticker_BTC_JPY, 'rejected'])
    expect(subscription_failed).to have_received(:call).once
    expect(ready).to have_received(:call).once

    client.ticker_btc_jpy = ->(_message) {}
    wait_for_subscription_writes(client.websocket_client)
    expect(transport).to have_received(:send).with('423["subscribe","lightning_ticker_BTC_JPY"]').once
  end

  it 'keeps the connection open when only a runtime subscription is pending at the setup deadline' do
    now = 100_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')
    now += 1_000
    client.subscribe('lightning_executions_BTC_JPY') { |_message| }
    wait_for_subscription_writes(client.websocket_client)
    receive_frame('431[null]')

    now = 110_000
    allow(transport).to receive(:open?).and_return(true)
    expect(transport).not_to receive(:close)
    client.websocket_client.instance_variable_get(:@subscriptions).expire(transport)
    receive_frame('432["rejected"]')

    expect(failure_notifications.pop(timeout: 5)).to eq([:lightning_executions_BTC_JPY, 'rejected'])
    expect(ready).to have_received(:call).once
  end

  context 'with runtime subscription deadlines' do
    let(:client) { realtime_client }
    let(:events) { Queue.new }
    let(:websocket) { client.websocket_client }
    let(:registry) { subscription_registry(client.websocket_client) }

    before do
      @now = 100_000
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { @now }
      allow(transport).to receive(:open?).and_return(true)
      allow(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
        before_write.call
        receive_frame('3')
        after_write.call
        true
      end
      client.executions_btc_jpy = ->(message) { events << message }
      receive_frame('0{"pingInterval":1000,"pingTimeout":2000}')
      receive_frame('431[null]')
      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end

    def pause_subscription_writer
      release = Queue.new
      allow(registry).to receive(:flush).and_wrap_original do |flush, generation|
        release.pop
        flush.call(generation)
      end
      yield
    ensure
      release.close
      wait_for_subscription_writes(client.websocket_client)
    end

    it 'continues delivering callbacks while a callback-initiated subscription write is blocked' do
      started = Queue.new
      release = Queue.new
      allow(transport).to receive(:send).with('422["subscribe","watchlist"]') do |_, &before_write|
        before_write.call
        started << Thread.current
        release.pop
        true
      end
      client.executions_btc_jpy = lambda do |message|
        client.subscribe(:watchlist) if message == 1
        events << message
      end

      receive_frame('42["lightning_executions_BTC_JPY",1]')
      writer = started.pop(timeout: 5)
      expect(writer).to be_a(Thread)
      expect(events.pop(timeout: 5)).to eq(1)
      receive_frame('42["lightning_executions_BTC_JPY",2]')
      expect(events.pop(timeout: 5)).to eq(2)
      expect(writer).to be_alive
    ensure
      release.close
      wait_for_subscription_writes(client.websocket_client)
    end

    def poll_after(milliseconds)
      @now += milliseconds
      websocket.send(:poll_transport)&.join(5)
    end

    it 'keeps the runtime deadline after malformed Unicode in nested values, keys or extra arguments' do
      client.ticker_btc_jpy = ->(_message) {}
      wait_for_subscription_writes(websocket)
      poll_after(9_000)

      receive_frame('432[{"errors":["\uDC00"]}]')
      receive_frame('432[{"errors":[{"\uDC00":1}]}]')
      receive_frame('432[null,"\uDC00"]')
      poll_after(1_000)

      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])
      expect(subscription_failed).to have_received(:call).once
    end

    it 'expires a runtime subscription while a heartbeat write is blocked' do
      started = Queue.new
      release = Queue.new
      allow(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:, &before_write|
        before_write.call
        started << true
        release.pop
        after_write.call
        true
      end
      client.ticker_btc_jpy = ->(_message) {}
      wait_for_subscription_writes(client.websocket_client)
      @now += 1_000
      ping = Timeout.timeout(5) { websocket.send(:poll_transport) }
      expect(started.pop(timeout: 5)).to be(true)

      poll_after(9_000)
      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])
      expect(ping).to be_alive
      expect(transport).to have_received(:send).with('2', after_write: kind_of(Proc)).once
    ensure
      release << true
      ping&.join(5)
    end

    it 'gives a queued subscription the full acknowledgment window after writing' do
      frame = '422["subscribe","lightning_ticker_BTC_JPY"]'
      pause_subscription_writer do
        client.ticker_btc_jpy = ->(_message) {}
        11.times { poll_after(1_000) }
        expect(transport).not_to have_received(:send).with(frame)
      end

      expect(transport).to have_received(:send).with(frame).once
      9.times { poll_after(1_000) }
      poll_after(999)
      expect(failure_notifications).to be_empty

      poll_after(1)
      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])
      2.times { poll_after(1_000) }
      receive_frame('432["late rejection"]')
      receive_frame('42["lightning_executions_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)
      expect(subscription_failed).to have_received(:call).once
    end

    [10_000, 10_001].each do |elapsed|
      it "reports one timeout when an acknowledgment arrives after #{elapsed} ms before polling" do
        client.ticker_btc_jpy = ->(_message) {}
        wait_for_subscription_writes(client.websocket_client)
        @now += elapsed
        receive_frame('432[null]')

        expect(failure_notifications.pop(timeout: 5))
          .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])
        poll_after(0)
        receive_frame('432["late rejection"]')
        receive_frame('42["lightning_executions_BTC_JPY",1]')
        expect(events.pop(timeout: 5)).to eq(1)

        client.ticker_btc_jpy = ->(_message) {}
        wait_for_subscription_writes(client.websocket_client)
        expect(transport).to have_received(:send).with('423["subscribe","lightning_ticker_BTC_JPY"]').once
        receive_frame('433[null]')
        expect(registry).to be_acknowledged(:lightning_ticker_BTC_JPY)
        expect(subscription_failed).to have_received(:call).once
        expect(ready).to have_received(:call).once
      end
    end

    it 'accepts a runtime acknowledgment just before its deadline' do
      client.ticker_btc_jpy = ->(_message) {}
      wait_for_subscription_writes(client.websocket_client)
      @now += 9_999
      receive_frame('432[null]')

      expect(registry).to be_acknowledged(:lightning_ticker_BTC_JPY)
      poll_after(1)
      receive_frame('42["lightning_executions_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)
      expect(subscription_failed).not_to have_received(:call)
    end

    it 'skips a canceled queued request even when the same channel is registered again' do
      pause_subscription_writer do
        client.ticker_btc_jpy = ->(_message) {}
        client.unsubscribe('lightning_ticker_BTC_JPY')
        client.ticker_btc_jpy = ->(message) { events << message }
      end

      expect(transport).not_to have_received(:send).with('422["subscribe","lightning_ticker_BTC_JPY"]')
      expect(transport).to have_received(:send).with('423["subscribe","lightning_ticker_BTC_JPY"]').once
      receive_frame('433[null]')
      receive_frame('42["lightning_ticker_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)
      expect(subscription_failed).not_to have_received(:call)
    end

    it 'rejects excess runtime subscriptions while dispatch is stalled and sends admitted commands in order' do
      stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 3)
      error = Bitflyer::Realtime::SubscriptionCapacityError
      started = Queue.new
      resume = Queue.new
      frames = []
      allow(transport).to receive(:send) do |frame, &before_write|
        before_write&.call
        frames << frame
        if frames.one?
          started << frame
          resume.pop
        end
        true
      end

      client.subscribe(:first) {}
      expect(started.pop(timeout: 5)).to eq('422["subscribe","first"]')
      dispatch = subscription_writer(client.websocket_client)
      client.subscribe(:canceled) {}
      expect { client.order_book(product_code: 'BTC_JPY') }.to raise_error(error)
      client.subscribe(:second) {}

      10.times do |index|
        expect { client.subscribe("excess_#{index}") {} }.to raise_error(error)
      end

      expect(registry.instance_variable_get(:@pending).size).to eq(3)
      %i[first canceled second].each { |channel| expect(registry).to be_pending(channel) }
      expect(websocket.channel_names).to eq(%i[lightning_executions_BTC_JPY first canceled second])

      client.unsubscribe(:lightning_executions_BTC_JPY)
      expect { client.unsubscribe(:first) }.to raise_error(error)
      expect(websocket.channel_names).to include(:first)
      client.unsubscribe(:canceled)
      client.subscribe(:last) {}

      resume.close
      expect(dispatch.join(5)).to eq(dispatch)
      expect(frames).to eq([
        '422["subscribe","first"]',
        '424["subscribe","second"]',
        '42["unsubscribe","lightning_executions_BTC_JPY"]',
        '425["subscribe","last"]'
      ])
      expect { client.subscribe(:after_dispatch) {} }.to raise_error(error)
      receive_frame('432[null]')
      client.subscribe(:after_dispatch) {}
      wait_for_subscription_writes(client.websocket_client)
      expect(frames.last).to eq('426["subscribe","after_dispatch"]')
    ensure
      resume&.close
      dispatch&.join(5)
    end

    it 'removes a rejected subscription while the writer queue is full and skips it on reconnect' do
      stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 1)
      client.subscribe(:rejected) {}
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('432["rejected"]')
      expect(failure_notifications.pop(timeout: 5)).to eq([:rejected, 'rejected'])
      client.subscribe(:retained) {}
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('433[null]')

      pause_subscription_writer do
        client.unsubscribe(:lightning_executions_BTC_JPY)
        client.unsubscribe(:rejected)
        expect(websocket.channel_callbacks).not_to have_key(:rejected)
        expect(websocket.channel_names).not_to include(:rejected)
      end
      expect(transport).to have_received(:send).with('42["unsubscribe","lightning_executions_BTC_JPY"]').once
      expect(transport).not_to have_received(:send).with('42["unsubscribe","rejected"]')

      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false, close_for_shutdown: nil)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      allow(transport).to receive(:reconnectable?).and_return(true)
      stub_transports(replacement)
      websocket.reconnect
      receive_frame('0{}', replacement_handlers)
      expect(replacement).to have_received(:send).with('421["subscribe","retained"]').once
      expect(replacement).not_to have_received(:send).with(/"subscribe","rejected"/)
    end

    it 'keeps the order book registered when its unsubscribe commands exceed capacity' do
      stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2)
      book = client.order_book(product_code: 'BTC_JPY')
      wait_for_subscription_writes(websocket)
      receive_frame('432[null]')
      receive_frame('433[null]')

      pause_subscription_writer do
        client.subscribe(:other) {}
        expect { client.release_order_book(product_code: 'BTC_JPY') }
          .to raise_error(Bitflyer::Realtime::SubscriptionCapacityError)
        expect(websocket.channel_names).to include(:lightning_board_BTC_JPY, :lightning_board_snapshot_BTC_JPY)
        expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)
      end

      expect(transport).not_to have_received(:send).with(/"unsubscribe"/)
    end

    it 'reuses a canceled order book subscription slot for an unsubscribe when the queue is full' do
      stub_const('Bitflyer::Realtime::SubscriptionCommandQueue::COMMAND_LIMIT', 2)
      delta = :lightning_board_BTC_JPY
      snapshot = :lightning_board_snapshot_BTC_JPY
      client.subscribe(delta) {}
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('432[null]')

      pause_subscription_writer do
        client.order_book(product_code: 'BTC_JPY')
        client.unsubscribe(delta)
        client.subscribe(:other) {}

        client.release_order_book(product_code: 'BTC_JPY')
        expect { client.subscribe(:excess) {} }.to raise_error(Bitflyer::Realtime::SubscriptionCapacityError)
        expect(websocket.channel_names).not_to include(delta, snapshot)
      end

      expect(transport).not_to have_received(:send).with('423["subscribe","lightning_board_snapshot_BTC_JPY"]')
      expect(transport).to have_received(:send).with('424["subscribe","other"]').ordered
      expect(transport).to have_received(:send).with('42["unsubscribe","lightning_board_BTC_JPY"]').once.ordered
    end

    it 'leaves no queued commands after repeated subscribe and unsubscribe pairs while dispatch is stalled' do
      pause_subscription_writer do
        100.times do
          client.ticker_btc_jpy = ->(_message) {}
          client.unsubscribe('lightning_ticker_BTC_JPY')
        end
      end

      expect(registry.instance_variable_get(:@pending).size).to eq(0)
      expect(registry).not_to be_pending(:lightning_ticker_BTC_JPY)
      expect(transport).not_to have_received(:send).with(/"subscribe","lightning_ticker_BTC_JPY"/)
      expect(websocket.channel_names).to eq([:lightning_executions_BTC_JPY])
      expect(transport).not_to have_received(:send).with(/"unsubscribe"/)
    end

    it 'expires each missing acknowledgment on its own deadline while pongs and other events continue' do
      client.subscribe('lightning_ticker_BTC_JPY') { |_message| }
      wait_for_subscription_writes(client.websocket_client)
      5.times { poll_after(1_000) }
      client.subscribe('lightning_ticker_SOL_JPY') { |_message| }
      wait_for_subscription_writes(client.websocket_client)
      4.times { poll_after(1_000) }
      expect(subscription_failed).not_to have_received(:call)

      poll_after(1_000)
      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])
      client.unsubscribe(:lightning_ticker_BTC_JPY)
      wait_for_subscription_writes(client.websocket_client)
      expect(transport).to have_received(:send).with('42["unsubscribe","lightning_ticker_BTC_JPY"]').once
      expect(subscription_failed).to have_received(:call).once
      receive_frame('432["late rejection"]')
      receive_frame('42["lightning_executions_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)

      5.times { poll_after(1_000) }
      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_SOL_JPY, 'Timed out waiting for subscription acknowledgment'])
      expect(subscription_failed).to have_received(:call).twice
      expect(transport).to have_received(:send).with('2', after_write: kind_of(Proc)).exactly(15).times
      expect(ready).to have_received(:call).once
    end

    it 'resubscribes a timed-out channel with a fresh acknowledgment ID' do
      client.ticker_btc_jpy = ->(_message) {}
      wait_for_subscription_writes(client.websocket_client)
      10.times { poll_after(1_000) }
      expect(failure_notifications.pop(timeout: 5))
        .to eq([:lightning_ticker_BTC_JPY, 'Timed out waiting for subscription acknowledgment'])

      client.ticker_btc_jpy = ->(message) { events << message }
      wait_for_subscription_writes(client.websocket_client)
      expect(transport).to have_received(:send).with('423["subscribe","lightning_ticker_BTC_JPY"]').once
      receive_frame('432["late rejection"]')
      receive_frame('433[null]')
      receive_frame('42["lightning_ticker_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)
      expect(subscription_failed).to have_received(:call).once
    end

    it 'continues polling and reconnects while a timeout handler blocks, discarding queued failures on close' do
      replacement = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false, close_for_shutdown: nil)
      replacement_handlers = {}
      stub_transport(replacement, replacement_handlers)
      stub_transports(replacement)
      release = Queue.new
      client.subscription_failed = lambda do |channel, _error|
        failure_notifications << channel
        release.pop
      end
      client.subscribe('lightning_ticker_BTC_JPY') { |_message| }
      client.subscribe('lightning_ticker_SOL_JPY') { |_message| }
      wait_for_subscription_writes(client.websocket_client)

      poll = Thread.new { poll_after(10_000) }
      expect(failure_notifications.pop(timeout: 5)).to eq(:lightning_ticker_BTC_JPY)
      expect(poll.join(5)).to eq(poll)
      poll_after(1_000)
      expect(transport).to have_received(:send).with('2', after_write: kind_of(Proc)).twice

      handlers.fetch(:close).call(nil)
      allow(transport).to receive(:reconnectable?).and_return(true)
      client.websocket_client.reconnect
      receive_frame('0{}', replacement_handlers)
      %w[431 432 433].each { |id| receive_frame("#{id}[null]", replacement_handlers) }
      receive_frame('42["lightning_executions_BTC_JPY",2]', replacement_handlers)
      release.close

      expect(events.pop(timeout: 5)).to eq(2)
      expect(failure_notifications).to be_empty
    ensure
      release&.close
      poll&.join(5)
    end

    it 'clears deadlines for acknowledged and unsubscribed requests' do
      client.subscribe('lightning_ticker_BTC_JPY') { |_message| }
      client.subscribe('lightning_ticker_SOL_JPY') { |_message| }
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('432[null]')
      receive_frame('432["duplicate rejection"]')
      client.unsubscribe('lightning_ticker_SOL_JPY')
      receive_frame('433["late rejection"]')

      11.times { poll_after(1_000) }
      receive_frame('42["lightning_executions_BTC_JPY",1]')
      expect(events.pop(timeout: 5)).to eq(1)
      expect(subscription_failed).not_to have_received(:call)
    end
  end

  it 'sends subscription changes in order when a send is in progress' do
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    subscribe_frame = '421["subscribe","lightning_ticker_BTC_JPY"]'
    unsubscribe_frame = '42["unsubscribe","lightning_ticker_BTC_JPY"]'
    frames = []
    allow(transport).to receive(:send) do |frame, &before_write|
      before_write&.call
      client.unsubscribe('lightning_ticker_BTC_JPY') if frame == subscribe_frame
      frames << frame
    end

    receive_frame('0{}')

    expect(frames).to eq([subscribe_frame, unsubscribe_frame])
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once
  end

  it 'delivers events after resubscribing a channel unsubscribed while its subscribe frame was dispatching' do
    client = realtime_client
    events = Queue.new
    client.ticker_btc_jpy = ->(_message) {}
    subscribe_frame = '421["subscribe","lightning_ticker_BTC_JPY"]'
    unsubscribe_frame = '42["unsubscribe","lightning_ticker_BTC_JPY"]'
    resubscribe_frame = '422["subscribe","lightning_ticker_BTC_JPY"]'
    frames = []
    allow(transport).to receive(:send) do |frame, &before_write|
      before_write&.call
      if frame == subscribe_frame
        client.unsubscribe('lightning_ticker_BTC_JPY')
        client.ticker_btc_jpy = ->(message) { events << message }
      end
      frames << frame
    end

    receive_frame('0{}')

    expect(frames).to eq([subscribe_frame, unsubscribe_frame, resubscribe_frame])
    receive_frame('432[null]')
    receive_frame('42["lightning_ticker_BTC_JPY",1]')
    expect(events.pop(timeout: 5)).to eq(1)
  end

  context 'when cancellation cannot start the subscription writer' do
    let(:client) { realtime_client }
    let(:websocket) { client.websocket_client }
    let(:registry) { subscription_registry(websocket) }
    let(:connection) { websocket.instance_variable_get(:@connection) }

    def fail_cancellation(*channels)
      allow(connection).to receive(:reset_backoff).and_call_original
      receive_frame('0{}')
      allow(Thread).to receive(:new).and_raise(ThreadError)
      expect { yield }.to raise_error(ThreadError)
      allow(Thread).to receive(:new).and_call_original

      expect(websocket.channel_names).to match_array(channels)
      channels.each { |channel| expect(registry).to be_awaiting_acknowledgment(channel) }
      expect(registry).not_to be_setup_acknowledged
      expect(connection).not_to have_received(:reset_backoff)
      expect(ready).not_to have_received(:call)
    end

    def expect_recovery(*channels)
      wait_for_subscription_writes(websocket)
      expect(websocket.channel_names).to be_empty
      channels.each_with_index do |channel, index|
        expect(transport).to have_received(:send).with(%(42["unsubscribe","#{channel}"])).once
        receive_frame("43#{index + 1}[null]")
      end
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once
      expect(connection).to have_received(:reset_backoff).once
    end

    it 'preserves the callback and completes setup when unsubscribe is retried' do
      callback = ->(_message) {}
      client.subscribe(:ticker, &callback)
      fail_cancellation(:ticker) { client.unsubscribe(:ticker) }
      expect(websocket.channel_callbacks.fetch(:ticker)).to equal(callback)

      client.unsubscribe(:ticker)
      expect_recovery(:ticker)
    end

    it 'preserves both feeds and completes setup when release_order_book is retried' do
      book = client.order_book(product_code: 'BTC_JPY')
      channels = %i[lightning_board_BTC_JPY lightning_board_snapshot_BTC_JPY]
      fail_cancellation(*channels) { client.release_order_book(product_code: 'BTC_JPY') }
      expect(client.order_book(product_code: 'BTC_JPY')).to equal(book)

      client.release_order_book(product_code: 'BTC_JPY')
      expect_recovery(*channels)
    end
  end

  it 'queues readiness behind a running market-data callback when the last pending channel is removed' do
    client = realtime_client
    started = Queue.new
    resume = Queue.new
    events = Queue.new
    allow(ready).to receive(:call) { events << [:ready, Thread.current] }
    client.ticker_btc_jpy = lambda do |message|
      started << Thread.current
      resume.pop
      events << message
    end
    client.executions_btc_jpy = ->(_message) {}

    receive_frame('0{}')
    receive_frame('431[null]')
    receive_frame('42["lightning_ticker_BTC_JPY","ticker"]')
    worker = started.pop(timeout: 5)
    expect(worker).to be_a(Thread)

    unsubscribe = Thread.new { client.unsubscribe('lightning_executions_BTC_JPY') }
    expect(unsubscribe.join(5)).to eq(unsubscribe)
    expect(ready).not_to have_received(:call)
    receive_frame('432[null]')
    resume.close

    expect(events.pop(timeout: 5)).to eq('ticker')
    expect(events.pop(timeout: 5)).to eq([:ready, worker])
    expect(ready).to have_received(:call).once
  ensure
    resume&.close
    unsubscribe&.join(5)
    client&.shutdown
  end

  it 'delivers readiness synchronously when registered after removing the last pending channel' do
    client = @client = Bitflyer.realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')
    client.unsubscribe('lightning_ticker_BTC_JPY')

    callers = []
    callback = -> { callers << Thread.current }
    2.times { client.ready = callback }

    expect(callers).to eq([Thread.current])
  end

  it 'waits for new acknowledgments after reconnecting and ignores replies from the previous socket' do
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')
    receive_frame('431[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once

    next_transport = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false, close_for_shutdown: nil)
    next_handlers = {}
    stub_transport(next_transport, next_handlers)
    stub_transports(next_transport)

    allow(transport).to receive(:reconnectable?).and_return(true)
    handlers.fetch(:close).call(nil)
    client.websocket_client.reconnect
    receive_frame('0{}', next_handlers)
    receive_frame('431[null]')
    expect(ready).to have_received(:call).once

    receive_frame('431[null]', next_handlers)
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).twice
  end

  it 'discards a full queue of deltas on disconnect and delivers replacement deltas in order' do
    stub_const("Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT", 1_024 * '"stale"'.bytesize)
    client = realtime_client
    next_transport = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false, close_for_shutdown: nil)
    next_handlers = {}
    stub_transport(next_transport, next_handlers)
    stub_transports(next_transport)
    started = Queue.new
    resume = Queue.new
    events = Queue.new
    client.ready = -> { events << 'ready' }
    client.board_btc_jpy = lambda do |delta|
      if delta == 'running'
        started << true
        resume.pop
      end
      events << delta
    end
    receive_frame('0{}')
    receive_frame('431[null]')
    expect(events.pop(timeout: 5)).to eq('ready')
    receive_frame('42["lightning_board_BTC_JPY","running"]')
    expect(started.pop(timeout: 5)).to be(true)
    receive_frame("42#{JSON.generate(['lightning_board_BTC_JPY', *Array.new(1_024, 'stale')])}")

    handlers.fetch(:close).call(nil)
    allow(transport).to receive(:reconnectable?).and_return(true)
    client.websocket_client.reconnect
    receive_frame('0{}', next_handlers)
    receive_frame('431[null]', next_handlers)
    receive_frame('42["lightning_board_BTC_JPY","first","second"]', next_handlers)
    resume << true

    expect(Array.new(4) { events.pop(timeout: 5) }).to eq(%w[running ready first second])
  ensure
    resume&.close
    client&.shutdown
  end

  it 'rejects deltas routed before close but enqueued after close or replacement' do
    client = realtime_client
    websocket = client.websocket_client
    next_transport = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false, close_for_shutdown: nil)
    next_handlers = {}
    stub_transport(next_transport, next_handlers)
    stub_transports(next_transport)
    events = Queue.new
    resume = Queue.new
    dispatcher = websocket.instance_variable_get(:@dispatcher)
    allow(dispatcher).to receive(:deliver_callbacks).and_wrap_original do |deliver|
      resume.pop
      deliver.call
    end
    client.board_btc_jpy = ->(delta) { events << delta }
    receive_frame('0{}')
    receive_frame('431[null]')
    subscriptions = websocket.instance_variable_get(:@subscriptions)
    allow(subscriptions).to receive(:message_token).and_wrap_original do |route, channel, messages, socket|
      token = route.call(channel, messages, socket)
      if socket.equal?(transport)
        handlers.fetch(:close).call(nil)
        messages.each { |message| dispatcher.enqueue_callback(channel, token, message, socket) }
        allow(transport).to receive(:reconnectable?).and_return(true)
        websocket.reconnect
      end
      token
    end

    receive_frame("42#{JSON.generate(['lightning_board_BTC_JPY', *Array.new(1_024, 'stale')])}")
    receive_frame('0{}', next_handlers)
    receive_frame('431[null]', next_handlers)
    receive_frame('42["lightning_board_BTC_JPY","fresh"]', next_handlers)
    resume << true

    expect(events.pop(timeout: 5)).to eq('fresh')
  ensure
    resume&.close
    client&.shutdown
  end

  it 'ignores an acknowledgment that was being read when the socket was replaced' do
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    receive_frame('0{}')

    next_transport = instance_double(Bitflyer::Realtime::Transport, send: nil, closed?: false)
    next_handlers = {}
    stub_transport(next_transport, next_handlers)
    stub_transports(next_transport)

    payload = double('old acknowledgment')
    allow(payload).to receive(:data) do
      allow(transport).to receive(:reconnectable?).and_return(true)
      client.websocket_client.reconnect
      receive_frame('0{}', next_handlers)
      '431[null]'
    end
    handlers.fetch(:message).call(payload)

    expect(next_transport).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]')
    expect(ready).not_to have_received(:call)

    receive_frame('431[null]', next_handlers)
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once
  end

  it 'leaves the replacement open when reading a disconnect frame from the previous socket' do
    websocket = realtime_client.websocket_client
    replacement = instance_double(Bitflyer::Realtime::Transport, close: nil)
    stub_transport(replacement, {})
    stub_transports(replacement)
    allow(transport).to receive(:close)

    payload = double('buffered disconnect frame')
    allow(payload).to receive(:data) do
      allow(transport).to receive_messages(closed?: true, reconnectable?: true)
      handlers.fetch(:close).call(nil)
      websocket.reconnect
      '41'
    end
    handlers.fetch(:message).call(payload)

    expect(websocket.websocket_client).to equal(replacement)
    expect(replacement).not_to have_received(:close)
  end

  it 'closes the active socket on a disconnect frame and reconnects' do
    websocket = realtime_client.websocket_client
    replacement = instance_double(Bitflyer::Realtime::Transport)
    stub_transport(replacement, {})
    stub_transports(replacement)
    allow(transport).to receive(:close) do
      allow(transport).to receive_messages(closed?: true, reconnectable?: true)
      handlers.fetch(:close).call(nil)
    end

    receive_frame('41')

    expect(transport).to have_received(:close).once
    websocket.reconnect
    expect(websocket.websocket_client).to equal(replacement)
  end

  it 'expires pending setup subscriptions only when polling their transport' do
    now = 100_000
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    client = realtime_client
    client.ticker_btc_jpy = ->(_message) {}
    websocket = client.websocket_client
    subscriptions = websocket.instance_variable_get(:@subscriptions)
    replacement = instance_double(Bitflyer::Realtime::Transport, send: true, open?: true, close: nil)
    replacement_handlers = {}
    stub_transport(replacement, replacement_handlers)
    stub_transports(replacement)
    allow(transport).to receive_messages(closed?: true, reconnectable?: true, close: nil)
    handlers.fetch(:close).call(nil)
    websocket.reconnect
    receive_frame('0{}', replacement_handlers)
    expect(replacement).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]').once

    now += 10_000
    subscriptions.expire(transport)
    expect(transport).not_to have_received(:close)
    expect(replacement).not_to have_received(:close)

    subscriptions.expire(replacement)
    expect(replacement).to have_received(:close).once
    expect(subscription_failed).not_to have_received(:call)
  end

  it 'signals readiness on setup when there are no subscriptions' do
    realtime_client
    receive_frame('0{}')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
    expect(ready).to have_received(:call).once
  end

  context 'while the ready callback blocks the worker' do
    let(:client) { realtime_client }
    let(:resume) { Queue.new }

    before do
      client.ready = lambda do
        ready_notifications << true
        resume.pop
      end
      receive_frame('0{}')
      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end

    after { resume.close }

    it 'discards queued private subscription failures even when the channel is resubscribed' do
      client.subscription_failed = ->(channel, _error) { failure_notifications << channel }
      client.subscribe(:child_order_events)
      client.unsubscribe(:child_order_events)
      expect(client.websocket_client.channel_names).to be_empty
      client.subscribe(:parent_order_events)
      client.subscribe(:child_order_events)
      client.ticker_btc_jpy = ->(message) { failure_notifications << message }
      receive_frame('42["lightning_ticker_BTC_JPY","done"]')
      resume.close

      expect(Array.new(3) { failure_notifications.pop(timeout: 5) }).to eq(
        [:parent_order_events, :child_order_events, 'done']
      )
    end

    it 'frees failure capacity immediately when a managed book is released and recreated' do
      stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 1)
      client.order_book(product_code: 'BTC_JPY')
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('431["denied"]')
      client.release_order_book(product_code: 'BTC_JPY')
      expect(client.websocket_client.channel_names).to be_empty

      client.order_book(product_code: 'BTC_JPY')
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('433["new failure"]')
      resume.close

      expect(failure_notifications.pop(timeout: 5)).to eq([:lightning_board_BTC_JPY, 'new failure'])
    end

    it 'keeps failures for explicitly registered feeds when releasing a book' do
      client.order_book(product_code: 'BTC_JPY')
      client.subscribe(:lightning_board_snapshot_BTC_JPY)
      wait_for_subscription_writes(client.websocket_client)
      receive_frame('431["delta"]')
      receive_frame('432["snapshot"]')
      client.release_order_book(product_code: 'BTC_JPY')
      resume.close

      expect(failure_notifications.pop(timeout: 5)).to eq([:lightning_board_snapshot_BTC_JPY, 'snapshot'])
    end

    it 'rejects a failure measured across release and recreation of a managed book' do
      stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 1)
      client.order_book(product_code: 'BTC_JPY')
      wait_for_subscription_writes(client.websocket_client)
      allow(JSON).to receive(:generate).and_call_original
      allow(JSON).to receive(:generate).with(1.5, allow_nan: true) do
        client.release_order_book(product_code: 'BTC_JPY')
        client.order_book(product_code: 'BTC_JPY')
        '1.5'
      end

      receive_frame('431[1.5]')
      client.subscribe(:child_order_events)
      resume.close

      expect(failure_notifications.pop(timeout: 5)).to match([:child_order_events, a_kind_of(String)])
    end

    it 'does not reserve capacity for a rejection canceled during payload measurement' do
      stub_const('Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_QUEUE_LIMIT', 1)
      client.subscribe(:lightning_ticker_BTC_JPY)
      wait_for_subscription_writes(client.websocket_client)
      allow(JSON).to receive(:generate).and_call_original
      allow(JSON).to receive(:generate).with(1.5, allow_nan: true) do
        client.unsubscribe(:lightning_ticker_BTC_JPY)
        client.subscribe(:lightning_ticker_BTC_JPY)
        '1.5'
      end

      receive_frame('431[1.5]')
      client.subscribe(:child_order_events)
      resume.close

      expect(failure_notifications.pop(timeout: 5)).to match([:child_order_events, a_kind_of(String)])
    end
  end

  it 'bounds pending failures independently of market data while processing acknowledgments and pongs' do
    client = realtime_client
    websocket = client.websocket_client
    resume = Queue.new
    failures = Queue.new
    ticks = Queue.new
    client.subscription_failed = lambda do |_channel, error|
      failures << error
      resume.pop if error == 'first'
    end
    receive_frame('0{}')
    client.ticker_btc_jpy = ->(message) { ticks << message }
    wait_for_subscription_writes(client.websocket_client)
    receive_frame('431[null]')
    client.executions_btc_jpy = ->(_message) {}
    wait_for_subscription_writes(client.websocket_client)
    receive_frame('432["first"]')
    expect(failures.pop(timeout: 5)).to eq('first')

    limit = Bitflyer::Realtime.const_get(:CallbackQueue).const_get(:FAILURE_NOTIFICATION_QUEUE_LIMIT)
    market_limit = Bitflyer::Realtime.const_get(:CallbackQueue).const_get(:CALLBACK_QUEUE_LIMIT)
    websocket.last_pong_at = 0
    reader = Thread.new do
      (limit + 2).times do |index|
        client.executions_btc_jpy = ->(_message) {}
        wait_for_subscription_writes(client.websocket_client)
        receive_frame("43#{index + 3}#{[index].to_json}")
      end
      receive_frame('3')
      receive_frame("42#{['lightning_ticker_BTC_JPY', *(0..market_limit)].to_json}")
    end
    expect(reader.join(5)).to eq(reader)
    expect(transport).to have_received(:send).with("42#{limit + 4}#{%w[subscribe lightning_executions_BTC_JPY].to_json}")
    expect(websocket.last_pong_at).to be_positive

    resume.close
    delivered = Array.new(market_limit) { ticks.pop(timeout: 5) || break }
    expect(delivered).to eq((0...market_limit).to_a)
    expect(Array.new(failures.size) { failures.pop }).to eq((0...limit).to_a)

    client.executions_btc_jpy = ->(_message) {}
    wait_for_subscription_writes(client.websocket_client)
    receive_frame("43#{limit + 5}#{['after drain'].to_json}")
    expect(failures.pop(timeout: 5)).to eq('after drain')
    expect(ticks).to be_empty
  ensure
    resume&.close
    reader&.join(5)
  end

  { ready: '431[null]', subscription_failed: '431["denied"]' }.each do |notification, acknowledgment|
    it "processes a pong while the #{notification} callback is blocked" do
      client = realtime_client
      websocket = client.websocket_client
      started = Queue.new
      resume = Queue.new
      client.public_send("#{notification}=", ->(*_args) { started << true; resume.pop })
      client.ticker_btc_jpy = ->(_message) {}
      receive_frame('0{}')
      websocket.last_pong_at = 0

      reader = Thread.new do
        receive_frame(acknowledgment)
        receive_frame('3')
      end

      expect(started.pop(timeout: 5)).to be(true)
      expect(reader.join(5)).to eq(reader)
      expect(websocket.last_pong_at).to be_positive
    ensure
      resume&.close
      reader&.join(5)
    end
  end

  context 'with credentials' do
    let(:key) { 'key' }
    let(:secret) { 'secret' }

    include_examples 'setup subscription recovery'

    it 'waits for the private subscription after authentication' do
      client = realtime_client
      events = Queue.new
      client.child_order_events = ->(message) { events << message }

      receive_frame('42["child_order_events","before setup"]')
      receive_frame('0{}')
      receive_frame('42["child_order_events","before authentication"]')
      expect(transport).to have_received(:queue_text).with(start_with('420["auth",'))
      expect(transport).not_to have_received(:send).with('421["subscribe","child_order_events"]')

      receive_frame('430[ null ]')
      expect { receive_frame('431[') }.not_to output.to_stdout
      receive_frame('4301[null]')
      receive_frame('431{}')
      receive_frame('42["child_order_events","before acknowledgment"]')
      expect(transport).to have_received(:send).with('421["subscribe","child_order_events"]')
      expect(ready).not_to have_received(:call)

      receive_frame("431[\n  null\n]")
      receive_frame('42["child_order_events","acknowledged"]')
      expect(events.pop(timeout: 5)).to eq('acknowledged')
      expect(ready_notifications.pop(timeout: 5)).to be(true)
      expect(ready).to have_received(:call).once

      receive_frame('430[null]')
      receive_frame('431[null]')
      expect(ready).to have_received(:call).once
    end

    it 'accepts a JSON acknowledgment through the WebSocket client adapter using the wire ID' do
      client = realtime_client
      client.child_order_events = ->(_message) {}

      receive_frame('0{}')
      receive_frame('430[null]')
      client.websocket_client.acknowledge_subscription(id: 0, json: '[null]')
      expect(ready).not_to have_received(:call)

      client.websocket_client.acknowledge_subscription(id: 1, json: '[null]')
      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end

    it 'reports a false subscription error and keeps ready pending after the other subscription succeeds' do
      client = realtime_client
      events = Queue.new
      client.child_order_events = ->(message) { events << message }
      client.ticker_btc_jpy = ->(message) { events << message }

      receive_frame('0{}')
      receive_frame('430[null]')
      receive_frame('431[false]')
      receive_frame('431[false]')
      receive_frame('432[null]')
      receive_frame('42["child_order_events","rejected"]')
      receive_frame('42["lightning_ticker_BTC_JPY",1]')

      expect(events.pop(timeout: 5)).to eq(1)
      expect(failure_notifications.pop(timeout: 5)).to eq([:child_order_events, false])
      expect(subscription_failed).to have_received(:call).once
      expect(ready).not_to have_received(:call)
    end
  end
end

describe Bitflyer::Realtime::WebSocketClient, 'packet handling' do
  include RealtimeTransports
  include SubscriptionWrites

  let(:socket) do
    instance_double(Bitflyer::Realtime::Transport, thread: nil, send: nil, queue_text: nil, close: nil, connect: nil,
                    open?: true, closed?: false, close_for_shutdown: nil)
  end
  let(:host) { 'wss://example.test' }
  let(:key) { nil }
  let(:secret) { nil }
  let(:client) { described_class.new(host: host, key: key, secret: secret) }
  let(:ready_notifications) { Queue.new }
  let(:ready) { -> { ready_notifications << true } }

  before do
    stub_transports(socket)
    allow(socket).to receive(:queue_text).and_yield
    allow(socket).to receive(:send) { |_frame, &before_write| before_write ? before_write.call : true }
    capture_lifecycle(socket, @handlers = {})
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
    client.ready = ready
  end

  after { client.shutdown }

  def receive_frame(data)
    @handlers.fetch(:message).call(double('frame', data: data))
  end

  it 'ignores malformed acknowledgments for unknown and queued subscription IDs' do
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |_message| }
    client.subscribe(channel_name: :lightning_executions_BTC_JPY) { |_message| }

    allow(socket).to receive(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]') do |_, &before_write|
      before_write.call
      expect { client.acknowledge_subscription(id: 2, json: '[') }.not_to raise_error
    end

    expect { client.acknowledge_subscription(id: 99, json: '[') }.not_to raise_error
    receive_frame('0{}')
    expect(socket).to have_received(:send).with('422["subscribe","lightning_executions_BTC_JPY"]')
    expect { client.acknowledge_subscription(id: 2, json: '[') }.to raise_error(JSON::ParserError)

    client.acknowledge_subscription(id: 1, json: '[null]')
    client.acknowledge_subscription(id: 2, json: '[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  end

  it 'ignores malformed acknowledgment JSON and accepts a corrected acknowledgment' do
    client.ready = nil
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |_message| }
    receive_frame('0{}')
    expect(socket).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]')

    expect { receive_frame('431[') }.not_to output.to_stdout
    receive_frame('431[null,"\q"]')
    receive_frame('431[null/*bad*/]')
    receive_frame("431[null//bad\n]")
    client.ready = ready
    expect(ready_notifications).to be_empty
    expect(socket).not_to have_received(:close)

    receive_frame('431[null,"//ok/*ok*/"]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  end

  context 'when decimal precision is configured' do
    let(:client) { described_class.new(host: host, key: key, secret: secret, decimal_class: BigDecimal) }

    it 'preserves event decimals alongside comment markers in strings' do
      events = Queue.new
      client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |message| events << message }
      receive_frame('0{}')
      receive_frame('431[null]')
      receive_frame('42["lightning_ticker_BTC_JPY",{"note":"//text","ltp":0.1234567890123456789}]')

      expect(events.pop(timeout: 5)).to eql('note' => '//text', 'ltp' => BigDecimal('0.1234567890123456789'))
    end
  end

  it 'discards malformed snapshots before updating the book or dispatching callbacks' do
    events = Queue.new
    book = client.order_book(product_code: 'BTC_JPY')
    client.subscribe(channel_name: :lightning_board_snapshot_BTC_JPY) { |message| events << message }
    receive_frame('0{}')
    receive_frame('431[null]')
    receive_frame('432[null]')

    snapshot = { 'bids' => [{ 'price' => 8, 'size' => 1 }], 'asks' => [] }
    subscriptions = client.instance_variable_get(:@subscriptions)
    allow(subscriptions).to receive(:deliver).and_call_original
    body = snapshot.to_json.delete_prefix('{')
    ['/*bad*/{', "//bad\n{", '{"extra":["\uDC00"],', '{"\uDC00":1,'].each do |prefix|
      receive_frame(%(42["lightning_board_snapshot_BTC_JPY",#{prefix}#{body}]))
      expect(book.current).to be_nil
    end

    expect(subscriptions).not_to have_received(:deliver)

    snapshot['note'] = 'quoted " //ok /*ok*/'
    receive_frame("42#{['lightning_board_snapshot_BTC_JPY', snapshot].to_json}")
    expect(book.current.best_bid.price).to eq(8)
    expect(events.pop(timeout: 5)).to eq(snapshot)
  end

  it 'ignores an oversized acknowledgment ID before integer conversion or JSON decoding' do
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |_message| }
    receive_frame('0{}')
    expect(socket).to have_received(:send).with('421["subscribe","lightning_ticker_BTC_JPY"]')

    id = '9' * 10_000
    converted = false
    trace = TracePoint.new(:c_call) do |call|
      converted = true if call.method_id == :to_i && call.self == id
    end
    allow(JSON).to receive(:parse).and_call_original
    expect(JSON).not_to receive(:parse).with('[false]')
    trace.enable { receive_frame("43#{id}[false]") }

    expect(converted).to be(false)
    expect(ready_notifications).to be_empty
    expect(socket).not_to have_received(:close)

    receive_frame('431[null]')
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  end

  it 'delivers public events without credentials while suppressing acknowledged private events' do
    events = Queue.new
    client.subscribe(channel_name: :parent_order_events) { |message| events << message }
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |message| events << message }
    receive_frame('0{}')
    receive_frame('431[null]')
    receive_frame('432[null]')
    receive_frame('42["parent_order_events","private"]')
    receive_frame('42["lightning_ticker_BTC_JPY","public"]')

    expect(events.pop(timeout: 5)).to eq('public')
  end

  it 'delivers the next ticker event after receiving an event without a channel' do
    events = Queue.new
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |message| events << message }
    receive_frame('0{}')
    receive_frame('431[null]')

    receive_frame('42[null,{"ltp":100}]')
    receive_frame('42["lightning_ticker_BTC_JPY",{"ltp":101}]')

    expect(events.pop(timeout: 5)).to eq('ltp' => 101)
  end

  it 'sets heartbeat intervals and signals readiness on handshake' do
    receive_frame('0{"pingInterval":10000,"pingTimeout":5000}')

    expect(client.ping_interval).to eq(10_000)
    expect(client.ping_timeout).to eq(5_000)
    expect(ready_notifications.pop(timeout: 5)).to be(true)
  end

  it 'updates the last pong time on a heartbeat response' do
    allow(Time).to receive(:now).and_return(Time.at(123))

    receive_frame('3')

    expect(client.last_pong_at).to eq(123)
  end

  it 'closes the socket on disconnect' do
    receive_frame('41')

    expect(socket).to have_received(:close).once
  end

  it 'caps pending payload bytes and frees them on dequeue and unsubscribe' do
    stub_const("Bitflyer::Realtime::CallbackQueue::CALLBACK_PAYLOAD_LIMIT", 8)
    started = Queue.new
    resume = Queue.new
    failures = Queue.new
    client.subscription_failed = ->(channel, error) { failures << [channel, error] }
    receive_frame('0{}')
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) do |message|
      started << message
      resume.pop
    end
    client.subscribe(channel_name: :lightning_ticker_ETH_JPY) { |message| started << message }
    client.subscribe(channel_name: :lightning_executions_BTC_JPY) { |_message| }
    receive_frame('42["lightning_ticker_BTC_JPY","first"]')
    expect(started.pop(timeout: 5)).to eq('first')

    # Three multibyte characters and their JSON quotes fill the budget.
    receive_frame('42["lightning_ticker_BTC_JPY","ééé","x"]')
    expect(client.take_callback_overflow).to be(true)
    expect(client.take_callback_overflow).to be(false)
    wait_for_subscription_writes(client)
    receive_frame('433["rejected"]')
    allow(Time).to receive(:now).and_return(Time.at(123))
    receive_frame('3')
    expect(client.last_pong_at).to eq(123)
    resume << true
    expect(started.pop(timeout: 5)).to eq('ééé')

    receive_frame('42["lightning_ticker_ETH_JPY","stale!"]')
    expect(client.take_callback_overflow).to be(false)
    client.unsubscribe(channel_name: :lightning_ticker_ETH_JPY)
    receive_frame('42["lightning_ticker_BTC_JPY","oversize","third"]')
    expect(client.take_callback_overflow).to be(true)
    resume << true
    expect(started.pop(timeout: 5)).to eq('third')
    expect(failures.pop(timeout: 5)).to eq([:lightning_executions_BTC_JPY, 'rejected'])

    client.shutdown
  ensure
    resume&.close
  end

  it 'caps pending subscription failure payload bytes and frees them on dequeue' do
    stub_const("Bitflyer::Realtime::CallbackQueue::FAILURE_NOTIFICATION_PAYLOAD_LIMIT", 8)
    started = Queue.new
    resume = Queue.new
    failures = Queue.new
    client.subscription_failed = lambda do |channel, error|
      started << true
      resume.pop
      failures << [channel, error]
    end
    receive_frame('0{}')
    client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |_message| }
    client.subscribe(channel_name: :lightning_ticker_ETH_JPY) { |_message| }
    client.subscribe(channel_name: :lightning_executions_BTC_JPY) { |_message| }

    wait_for_subscription_writes(client)
    receive_frame('431["x"]')
    expect(started.pop(timeout: 5)).to be(true)

    # Four multibyte characters plus the JSON quotes exceed the budget.
    receive_frame('432["éééé"]')

    # Three multibyte characters plus the JSON quotes fit exactly.
    receive_frame('433["ééé"]')
    resume << true
    expect(failures.pop(timeout: 5)).to eq([:lightning_ticker_BTC_JPY, 'x'])
    expect(started.pop(timeout: 5)).to be(true)
    resume << true
    expect(failures.pop(timeout: 5)).to eq([:lightning_executions_BTC_JPY, 'ééé'])

    client.shutdown
  ensure
    resume&.close
  end

  it 'frees callback capacity on unsubscribe and preserves the order of other queued events' do
    channel = :lightning_ticker_BTC_JPY
    started = Queue.new
    resume = Queue.new
    events = Queue.new
    callback = lambda do |message|
      if message == 'running'
        started << true
        resume.pop
      end
      events << message
    end
    receive_frame('0{}')
    client.subscribe(channel_name: channel, &callback)
    client.subscribe(channel_name: :lightning_ticker_ETH_JPY) { |message| events << message }
    receive_frame('42["lightning_ticker_BTC_JPY","running"]')
    expect(started.pop(timeout: 5)).to be(true)

    receive_frame('42["lightning_ticker_ETH_JPY","first"]')
    receive_frame("42#{JSON.generate([channel, *Array.new(1_022, 'stale')])}")
    receive_frame('42["lightning_ticker_ETH_JPY","second"]')
    receive_frame('42["lightning_ticker_ETH_JPY","overflow"]')
    client.unsubscribe(channel_name: channel)
    receive_frame('42["lightning_ticker_ETH_JPY","third"]')
    client.subscribe(channel_name: channel, &callback)
    receive_frame('42["lightning_ticker_BTC_JPY","fresh"]')
    resume << true

    expect(Array.new(5) { events.pop(timeout: 5) }).to eq(%w[running first second third fresh])
  ensure
    resume.close
  end

  it 'delivers the complete decoded large board event to its callback' do
    events = Queue.new
    channel = :lightning_board_BTC_JPY
    board = {
      'mid_price' => 5_000_000,
      'bids' => Array.new(3_000) { |index| { 'price' => 5_000_000 - index, 'size' => 0.125 } },
      'asks' => [{ 'price' => 5_000_001, 'size' => 0.25 }]
    }
    client.subscribe(channel_name: channel) { |message| events << message }

    receive_frame("42#{JSON.pretty_generate([channel, board])}")

    expect(events.pop(timeout: 5)).to eq(board)
  end

  context 'with API credentials' do
    include BlockedStdout

    let(:key) { 'key' }
    let(:secret) { 'secret' }

    shared_examples 'a rejected authentication response' do |response|
      it 'suppresses private events and closes the connection' do
        events = Queue.new
        client.subscribe(channel_name: :parent_order_events) { |message| events << message }
        client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |message| events << message }
        receive_frame('0{}')
        receive_frame('42["parent_order_events","before rejection"]')
        receive_frame('42["lightning_ticker_BTC_JPY","public"]')
        expect(events.pop(timeout: 5)).to eq('public')

        receive_frame("430#{response}")
        receive_frame('430[null]')
        receive_frame('431[null]')
        receive_frame('42["parent_order_events","after rejection"]')

        expect(socket).to have_received(:close).once
        expect(socket).not_to have_received(:send).with('421["subscribe","parent_order_events"]')
        expect(events).to be_empty
      end
    end

    it_behaves_like 'a rejected authentication response', '[{"message":"Invalid API key"}]'
    it_behaves_like 'a rejected authentication response', '[]'
    it_behaves_like 'a rejected authentication response', '['
    it_behaves_like 'a rejected authentication response', '[null,"\q"]'

    it_behaves_like 'a rejected authentication response', '[null,"\uDC00"]'
    it_behaves_like 'a rejected authentication response', '[null,{"errors":["\uDC00"]}]'
    it_behaves_like 'a rejected authentication response', '[null,{"\uDC00":1}]'

    it 'reports authentication failure when a permissive parser returns invalid UTF-8' do
      receive_frame('0{}')
      response = '[null,"value"]'
      expect(JSON).to receive(:parse).with(response, any_args).and_return([nil, "\xED\xB0\x80"])

      receive_frame("430#{response}")

      errors = []
      client.disconnected = ->(error) { errors << error }
      expect(errors.map(&:message)).to eq(["Authentication failed: #{response}"])
    end

    it 'accepts Unicode text and valid surrogate pairs in authentication responses' do
      receive_frame('0{}')
      receive_frame('430[null,{"café":["\uD83D\uDE00"]}]')

      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end

    ['[', '[null/*comment*/]', "[null//comment\n]"].each do |response|
      it "closes the connection, reports #{response.inspect} and stops reconnecting" do
        receive_frame('0{}')
        receive_frame("430#{response}")

        errors = []
        client.disconnected = ->(error) { errors << error }

        allow(socket).to receive(:reconnectable?).and_return(true)
        client.reconnect

        expect(socket).to have_received(:close).once
        expect(socket).to have_received(:connect).once
        expect(errors).to match([
          an_instance_of(RuntimeError).and(have_attributes(message: "Authentication failed: #{response}"))
        ])
      end
    end

    it 'accepts comment-like text inside authentication response strings' do
      receive_frame('0{}')
      receive_frame('430[null,"escaped \\" // text /* more */"]')

      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end

    it 'reports the authentication rejection even when closing the socket fails' do
      allow(socket).to receive(:close).and_raise(Errno::ECONNRESET)
      response = '[{"message":"Invalid API key"}]'
      receive_frame('0{}')
      receive_frame("430#{response}")

      errors = []
      client.disconnected = ->(error) { errors << error }

      expect(socket).to have_received(:close).once
      expect(errors).to match([
        an_instance_of(RuntimeError).and(have_attributes(message: "Authentication failed: #{response}"))
      ])
    end

    it 'delivers the next private event after malformed JSON with stdout blocked' do
      events = Queue.new
      client.subscribe(channel_name: :child_order_events) { |message| events << message }
      receive_frame('0{}')
      receive_frame('430[null]')
      receive_frame('431[null]')

      with_blocked_stdout do
        receive_frame('42["child_order_events",{"order_id":INVALID"demo-private-order"}]')
        receive_frame('42["child_order_events",{"order_id":"\q"}]')
        receive_frame('42["child_order_events",{"order_id":"valid-order"}]')
      end
      expect(events.pop(timeout: 5)).to eq({ 'order_id' => 'valid-order' })
    end

    it 'logs a fixed diagnostic for a private callback error and delivers the next event' do
      sizes = Queue.new
      client.subscribe(channel_name: :child_order_events) { |event| sizes << Integer(event.fetch('size')) }
      receive_frame('0{}')
      receive_frame('430[null]')
      receive_frame('431[null]')

      original_stdout = $stdout
      IO.pipe do |reader, writer|
        writer.sync = true
        $stdout = writer
        expect do
          receive_frame('42["child_order_events",{"size":"demo-private-size"}]')
          receive_frame('42["child_order_events",{"size":2}]')
          expect(sizes.pop(timeout: 5)).to eq(2)
          expect(IO.select([reader], nil, nil, 5)).to be_truthy
          expect(reader.gets).to eq("Realtime callback failed\n")
        end.to output('').to_stderr
      ensure
        $stdout = original_stdout
      end
    end

    it 'requests authentication on handshake and signals readiness on acknowledgement' do
      receive_frame('0{}')

      expect(socket).to have_received(:queue_text).with(start_with('420["auth",')).once
      expect(ready_notifications).to be_empty

      receive_frame('430[null]')

      expect(ready_notifications.pop(timeout: 5)).to be(true)
    end
  end
end

describe Bitflyer::Realtime::WebSocketClient, 'debug logging' do
  include RealtimeTransports
  subject(:client) { described_class.new(host: 'wss://example.test', key: 'key', secret: 'secret', debug: true) }

  let(:socket) do
    instance_double(Bitflyer::Realtime::Transport, thread: nil, connect: nil, send: nil, queue_text: nil,
                    closed?: false, close_for_shutdown: nil)
  end

  before do
    allow(socket).to receive(:queue_text).and_yield
    allow(socket).to receive(:send) { |_, &before_write| before_write.call }
    stub_transports(socket)
    allow_any_instance_of(Bitflyer::Realtime::ConnectionLifecycle).to receive(:start_monitoring)
  end

  after { client.shutdown }

  def capture_debug_logs
    original_stdout = $stdout
    IO.pipe do |reader, writer|
      writer.sync = true
      $stdout = writer
      yield
      client.debug_log('End of diagnostic capture')

      Timeout.timeout(5) do
        reader.each_line(chomp: true).take_while { |line| line != 'End of diagnostic capture'.inspect }
      end
    end
  ensure
    $stdout = original_stdout
  end

  it 'logs errors when debugging is enabled' do
    error = IOError.new('connection closed')

    expect(capture_debug_logs { client.handle_error(error: error) }).to include(error.inspect)
  end

  context 'with the default debug setting' do
    subject(:client) { described_class.new(host: 'wss://example.test', key: 'key', secret: 'secret') }

    it 'delivers ticker events without passing packet or event diagnostics to debug_log' do
      received = Queue.new
      client.subscribe(channel_name: :lightning_ticker_BTC_JPY) { |message| received << message }
      %w[0{} 430[null] 431[null]].each { |data| client.handle_message(payload: double(data: data)) }

      allow(client).to receive(:debug_log).and_call_original
      client.handle_message(payload: double(data: '42["lightning_ticker_BTC_JPY",{"ltp":123}]'))

      expect(received.pop(timeout: 5)).to eq('ltp' => 123)
      expect(client).not_to have_received(:debug_log)
    end

    it 'keeps errors off stdout' do
      expect { client.handle_error(error: IOError.new('connection closed')) }.not_to output.to_stdout
    end
  end

  it 'discards malformed events without logging their contents and delivers the next valid event' do
    order = { 'order_id' => 'dummy-private-order' }
    valid_event = ['child_order_events', [order]]
    malformed_events = [[valid_event], [order], 'child_order_events']
    received = Queue.new

    logs = capture_debug_logs do
      client.subscribe(channel_name: :child_order_events) { |message| received << message }
      %w[0{} 430[null] 431[null]].each { |data| client.handle_message(payload: double(data: data)) }
      (malformed_events + [valid_event]).each do |event|
        client.handle_message(payload: double(data: "42#{event.to_json}"))
      end
    end

    expect(logs.join).not_to include('dummy-private-order')
    expect(logs.grep(/Received event on/)).to eq(['Received event on child_order_events'.inspect])
    expect(received.pop(timeout: 5)).to eq([order])
  end

  %w[child_order_events parent_order_events].each do |channel_name|
    it "logs only packet metadata and delivers the original #{channel_name} event" do
      event = [{ "#{channel_name.delete_suffix('_events')}_id" => 'dummy-private-order', 'size' => 0.1 }]
      payload = double('frame', data: "42#{[channel_name, event].to_json}")
      received = Queue.new
      expected_log = ['Received packet 42', "Received event on #{channel_name}"].map(&:inspect)

      logs = capture_debug_logs do
        client.subscribe(channel_name: channel_name.to_sym) { |message| received << message }
        %w[0{} 430[null] 431[null]].each { |data| client.handle_message(payload: double(data: data)) }
        client.handle_message(payload: payload)
      end
      expect(logs).to include('Authenticated'.inspect)
      expect(logs.last(2)).to eq(expected_log)
      expect(received.pop(timeout: 5)).to eq(event)
    end
  end
end
