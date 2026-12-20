# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'timeout'
require 'uri'
require 'websocket/driver'
require_relative 'close_observer_dispatcher'
require_relative 'observer_dispatcher'

module Bitflyer
  module Realtime
    class Transport # rubocop:disable Metrics/ClassLength
      HANDSHAKE_TIMEOUT = 10
      MAX_MESSAGE_SIZE = 1024 * 1024
      MAX_PENDING_OBSERVERS = ObserverDispatcher::MAX_PENDING
      MAX_OUTBOUND_FRAMES = 256
      MAX_OUTBOUND_BYTES = 8 * 1024 * 1024
      READ_SIZE = 16 * 1024
      WRITE_TIMEOUT = 10

      attr_reader :url, :thread

      def self.default_ssl_context
        trust_store = OpenSSL::X509::Store.new
        trust_store.set_default_paths
        OpenSSL::SSL::SSLContext.new.tap do |context|
          context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER, verify_hostname: true, cert_store: trust_store)
        end
      end

      def initialize(lifecycle: nil, ssl_context: nil, close_observers: CloseObserverDispatcher.new,
                     observer_dispatcher: ObserverDispatcher.new)
        @ssl_context = ssl_context
        @close_observers = close_observers
        @driver_lock = Mutex.new
        @write_lock = Mutex.new
        @outbound_lock = Mutex.new
        @outbound_ready = ConditionVariable.new
        @outbound_frames = []
        @outbound_bytes = 0
        @close_lock = Mutex.new
        @lifecycle = lifecycle
        @observers = {}
        @observer_dispatcher = observer_dispatcher
        @close_state = nil
      end

      def on(event, &observer)
        @observers[event] = observer
      end

      def connect(url)
        uri = URI.parse(url)
        raise ArgumentError, 'Realtime connections require TLS' unless %w[https wss].include?(uri.scheme)

        @url = url.sub(/\Ahttps:/, 'wss:')
        @socket = connect_tls(uri)
        setup_driver.start
        flush_writes
        # Publish the reader thread before it can parse a setup frame.
        @driver_lock.synchronize do
          Thread.new { write_outbound_frames }
          @thread = Thread.new { read_messages }
        end
      ensure
        terminate(notify: false) unless @thread
      end

      def open?
        !closed? && @driver&.state == :open
      end

      def closed?
        @socket.nil? || !@close_state.nil? || !@write_timeout.nil? || !@outbound_overflow.nil?
      end

      def reconnectable?
        @close_state == :closed
      end

      def send(data, after_write: nil, &before_write)
        allowed = true
        guard = -> { allowed = before_write.call } if before_write
        sent = flush_writes { encode_text(data, guard, after_write) }
        sent == true && allowed && !closed?
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        terminate(e)
        false
      end

      def queue_text(data, &before_write)
        encode_text(data, before_write, nil)
        @outbound_lock.synchronize { @outbound_ready.signal unless @outbound_frames.empty? }
      rescue IOError => e
        terminate(e)
      end

      def close
        @driver_lock.synchronize { @driver&.close if open? }
        flush_writes(wait: false)
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error
        nil
      ensure
        terminate
      end

      def close_for_shutdown
        terminate
      end

      def write(data)
        # The driver writes while encoding or parsing under its lock. Drain the
        # resulting frames separately so TLS writes cannot hold that lock.
        @outbound_lock.synchronize do
          raise IOError, 'WebSocket is closed' if closed?

          bytes = data.bytesize
          check_outbound_limit(bytes)
          @outbound_frames << [data, @frame_write_guard, @frame_write_completion]
          @outbound_bytes += bytes
          bytes
        end
      end

      private

      def encode_text(data, guard, after_write)
        @driver_lock.synchronize do
          # The driver enqueues the encoded frame synchronously via write.
          @frame_write_guard = guard
          @frame_write_completion = after_write
          @driver&.text(data) if open?
        ensure
          @frame_write_guard = @frame_write_completion = nil
        end
      end

      def check_outbound_limit(bytes)
        return if @outbound_frames.size < MAX_OUTBOUND_FRAMES && @outbound_bytes + bytes <= MAX_OUTBOUND_BYTES

        error = IOError.new('WebSocket outbound queue limit exceeded')
        @outbound_overflow = error
        raise error
      end

      def flush_writes(wait: true)
        return unless wait ? @write_lock.lock : @write_lock.try_lock

        begin
          result = yield if block_given?
          while (frame = next_outbound_frame)
            write_frame(frame)
          end
          result
        ensure
          @write_lock.unlock if @write_lock.owned?
        end
      end

      def next_outbound_frame
        @driver_lock.synchronize do
          frame = @outbound_lock.synchronize do
            queued = @outbound_frames.shift unless closed?
            @outbound_bytes -= queued.first.bytesize if queued
            queued
          end
          frame
        end
      end

      def write_outbound_frames
        while wait_for_outbound_frames
          close_event = @outbound_lock.synchronize { @reply_close }
          flush_writes
          return dispatch_event(*close_event) if close_event
        end
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        terminate(e)
      end

      def wait_for_outbound_frames
        @outbound_lock.synchronize do
          @outbound_ready.wait(@outbound_lock) while @outbound_frames.empty? && !@reply_close && !closed?
          !closed?
        end
      end

      def write_frame(frame)
        data, guard, completion = frame
        socket = @socket
        raise IOError, 'WebSocket is closed' if closed? || !socket
        return if guard && !guard.call

        Timeout.timeout(WRITE_TIMEOUT) { socket.write(data) }
        completion&.call
      rescue Timeout::Error => e
        @write_timeout = e
        raise
      end

      def setup_driver
        @events = []
        # The driver's buffer check counts the full read and up to 128 consumed bytes.
        driver = WebSocket::Driver.client(self, max_length: MAX_MESSAGE_SIZE + READ_SIZE + 128)
        %i[open message error close].each do |event|
          driver.on(event) { |event_data| @events << [event, event_data] }
        end
        @driver = driver
      end

      def connect_tls(uri)
        # @type var tcp: TCPSocket?
        # @type var connected: (OpenSSL::SSL::SSLSocket | TCPSocket)?
        hostname = uri.hostname
        raise ArgumentError, 'Realtime connections require a TLS hostname' unless hostname

        context = @ssl_context || self.class.default_ssl_context
        tcp = TCPSocket.new(hostname, uri.port || 443)
        socket = OpenSSL::SSL::SSLSocket.new(tcp, context)
        socket.sync_close = true
        socket.hostname = hostname
        connected = complete_tls_handshake(socket)
      ensure
        tcp&.close unless connected
      end

      def complete_tls_handshake(socket)
        socket.connect
      rescue OpenSSL::SSL::SSLError => e
        raise unless e.message.end_with?(': unexpected eof while reading')

        raise EOFError, e.message
      end

      def read_messages
        # @type var failure: StandardError?
        socket = @socket
        return unless socket

        read_handshake(socket)
        parse(socket.readpartial(READ_SIZE)) until closed? || @reply_close
      rescue EOFError
        nil
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        failure = e
      ensure
        terminate(failure) unless @reply_close
      end

      def read_handshake(socket)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + HANDSHAKE_TIMEOUT
        until closed? || open? || @reply_close
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise Timeout::Error, 'WebSocket upgrade timed out' unless remaining.positive?

          parse(Timeout.timeout(remaining) { socket.readpartial(READ_SIZE) })
        end
      end

      def parse(data)
        events = @driver_lock.synchronize do
          @driver&.parse(data)
          @outbound_lock.synchronize { @outbound_ready.signal unless @outbound_frames.empty? }
          @events.shift(@events.size)
        end
        # Callbacks can send messages or shut down the client.
        events.each do |event, payload|
          break if closed?

          return queue_reply_close(event, payload) if %i[error close].include?(event)

          dispatch_event(event, payload)
        end
      end

      def queue_reply_close(event, payload)
        # Let the writer send the driver's close frame before closing the socket.
        @outbound_lock.synchronize do
          @reply_close = [event, payload]
          @outbound_ready.signal
        end
      end

      def dispatch_event(event, payload)
        case event
        when :error then terminate(payload)
        when :close then terminate
        when :open
          @lifecycle&.transport_opened(self)
          enqueue_observer(:open, payload)
        when :message then dispatch_message(payload)
        end
      end

      def dispatch_message(payload)
        if payload.data.bytesize > MAX_MESSAGE_SIZE
          return terminate(WebSocket::Driver::ProtocolError.new('WebSocket message length too large'))
        end

        @lifecycle&.transport_message(self, payload)
        enqueue_observer(:message, payload)
      end

      def enqueue_observer(event, payload)
        observer = @observers[event]
        return unless observer

        @outbound_lock.synchronize do
          @observer_dispatcher.dispatch(self, observer, payload) unless @close_state
        end
      end

      def terminate(error = nil, notify: true)
        # @type var closing: bool
        closing = false
        socket, close_error = @close_lock.synchronize do
          return if @close_state

          closing = true
          @outbound_lock.synchronize do
            @observer_dispatcher.discard(self)
            @close_state = :closing
            @outbound_frames.clear
            @outbound_bytes = 0
            @outbound_ready.signal
          end
          [@socket, close_socket(@socket)]
        end
        notify_close(error, close_error) if socket && notify
      ensure
        @close_state = :closed if closing
      end

      def notify_close(error, close_error)
        failure = @outbound_overflow || @write_timeout || error || close_error
        @lifecycle&.handle_close(socket: self, error: failure, complete_close: -> { @close_state = :closed })
        @close_state = :closed
        observer = @observers[:close]
        @close_observers.dispatch(observer, failure) if observer
      end

      def close_socket(socket)
        # SSLSocket#close flushes pending writes, which can stall on the same peer.
        socket = socket.io if (@write_timeout || @outbound_overflow) && socket.is_a?(OpenSSL::SSL::SSLSocket)
        socket&.close
        nil
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        e
      end
    end
  end
end
