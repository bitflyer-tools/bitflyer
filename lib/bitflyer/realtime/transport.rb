# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'timeout'
require 'uri'
require 'websocket/driver'
require_relative 'close_observer_dispatcher'
require_relative 'observer_dispatcher'
require_relative 'transport/outbound_queue'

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
        @outbound = OutboundQueue.new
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
        @socket.nil? || !@close_state.nil? || !terminal_write_failure.nil?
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
        raise IOError, 'WebSocket is closed' if closed?

        @outbound.publish(data, @frame_write_guard, @frame_write_completion)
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

      def flush_writes(wait: true)
        return unless wait ? @write_lock.lock : @write_lock.try_lock

        begin
          result = yield if block_given?
          # Leave new replies for the next flush so waiting senders can acquire the lock.
          @outbound.size.times do
            frame = next_outbound_frame
            break unless frame

            write_frame(frame)
          end
          result
        ensure
          @write_lock.unlock if @write_lock.owned?
        end
      end

      def next_outbound_frame
        @driver_lock.synchronize { @outbound.take unless closed? }
      end

      def write_outbound_frames
        while (work = @outbound.wait_for_work)
          # A synchronous sender may still be writing the last frame when the queue is empty.
          flush_writes
          return dispatch_event(*work) if work.is_a?(Array)
        end
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        terminate(e)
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
        parse(socket.readpartial(READ_SIZE)) until closed? || @outbound.closing?
      rescue EOFError
        nil
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        failure = e
      ensure
        terminate(failure) unless @outbound.closing?
      end

      def read_handshake(socket)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + HANDSHAKE_TIMEOUT
        until closed? || open? || @outbound.closing?
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise Timeout::Error, 'WebSocket upgrade timed out' unless remaining.positive?

          parse(Timeout.timeout(remaining) { socket.readpartial(READ_SIZE) })
        end
      end

      def parse(data)
        events = @driver_lock.synchronize do
          @driver&.parse(data)
          @events.shift(@events.size)
        end
        # Callbacks can send messages or shut down the client.
        events.each do |event, payload|
          break if closed?

          return @outbound.defer_close(event, payload) if %i[error close].include?(event)

          dispatch_event(event, payload)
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

        @close_lock.synchronize do
          @observer_dispatcher.dispatch(self, observer, payload) unless @close_state
        end
      end

      def terminate(error = nil, notify: true)
        # @type var closing: bool
        closing = false
        socket, close_error = @close_lock.synchronize do
          return if @close_state

          closing = true
          @observer_dispatcher.discard(self)
          @close_state = :closing
          @outbound.stop
          [@socket, close_socket(@socket)]
        end
        notify_close(error, close_error) if socket && notify
      ensure
        @close_state = :closed if closing
      end

      def terminal_write_failure
        @outbound.overflow || @write_timeout
      end

      def notify_close(error, close_error)
        failure = terminal_write_failure || error || close_error
        @lifecycle&.handle_close(socket: self, error: failure, complete_close: -> { @close_state = :closed })
        @close_state = :closed
        observer = @observers[:close]
        @close_observers.dispatch(observer, failure) if observer
      end

      def close_socket(socket)
        # SSLSocket#close flushes pending writes, which can stall on the same peer.
        abort_write = @write_lock.locked? || terminal_write_failure
        socket = socket.io if abort_write && socket.is_a?(OpenSSL::SSL::SSLSocket)
        socket&.close
        nil
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error => e
        e
      end
    end
  end
end
