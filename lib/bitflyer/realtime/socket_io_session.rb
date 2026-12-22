# frozen_string_literal: true

require 'json'
require 'openssl'
require 'securerandom'
require_relative 'socket_io_protocol'

module Bitflyer
  module Realtime
    class SocketIOSession
      RESPONSE_TIMEOUT_MS = 10_000
      private_constant :RESPONSE_TIMEOUT_MS

      def initialize(connection, heartbeat, subscriptions, dispatcher, credentials, log)
        @connection = connection
        @heartbeat = heartbeat
        @subscriptions = subscriptions
        @dispatcher = dispatcher
        @key, @secret = credentials
        @log = log
      end

      def opened
        @session_deadline = [monotonic_milliseconds + RESPONSE_TIMEOUT_MS, :setup]
      end

      def reset = @authentication_state = nil

      def replace
        reset
        @session_deadline = nil
      end

      def handle_message(payload:, socket: @connection.transport) # rubocop:disable Metrics/CyclomaticComplexity
        return if @connection.synchronize { @connection.inactive? }

        prefix = /\A\d+/.match(payload.data)
        return unless prefix

        code = prefix[0]
        @log.call "Received packet #{code}"

        case code
        when '0' then setup_by_response(json: prefix.post_match, socket: socket)
        when '3' then @heartbeat.receive_pong(socket: socket)
        when '41' then @connection.disconnect(socket: socket)
        when '42' then emit_message(json: prefix.post_match, socket: socket)
        when SocketIOProtocol::AUTHENTICATION_ACK then authenticated(json: prefix.post_match, socket: socket)
        when SocketIOProtocol::SUBSCRIPTION_ACK
          id = Regexp.last_match(1)
          SocketIOProtocol.acknowledge_subscription(@subscriptions, id, prefix.post_match, socket) if id
        end
      rescue StandardError
        nil
      end

      def setup_by_response(json:, socket: @connection.transport)
        return unless apply_setup(SocketIOProtocol.decode_setup(json), socket)

        if @key && @secret
          authenticate(socket: socket)
        else
          @subscriptions.subscribe_channels(socket: socket)
        end
      end

      def authenticated(json:, socket: @connection.transport)
        return unless accept_authentication_response(socket)
        return reject_authentication(json, socket: socket) unless authentication_succeeded?(json)

        @log.call 'Authenticated'
        @subscriptions.subscribe_channels(socket: socket, authenticated: true)
      end

      def authentication_succeeded?(json)
        # Older JSON parsers allow comments. A slash is only valid inside a JSON string.
        return false if json.include?('/') && json.b.gsub(/"(?:[^"\\]++|\\.)*+"/, '').include?('/')

        arguments = JSON.parse(json)
        arguments.is_a?(Array) && !arguments.empty? && arguments.first.nil?
      rescue JSON::ParserError
        false
      end

      def session_expired?(socket)
        stage = @connection.synchronize do
          deadline = @session_deadline
          return false if @connection.inactive? || !@connection.transport.equal?(socket) || !deadline.is_a?(Array)
          return false unless session_deadline_elapsed?(deadline)

          @session_deadline = :expired
          deadline[1]
        end
        @log.call "Timed out waiting for Socket.IO #{stage} response"
        socket.close
        true
      end

      def authenticate(socket: @connection.transport)
        @log.call 'Authenticate'
        timestamp = Time.now.to_i
        nonce = SecureRandom.hex(16)
        signature = OpenSSL::HMAC.hexdigest(OpenSSL::Digest.new('sha256'), @secret.to_s, timestamp.to_s + nonce)
        auth_params = {
          api_key: @key,
          timestamp: timestamp,
          nonce: nonce,
          signature: signature
        }
        @connection.synchronize do
          return if !@connection.transport.equal?(socket) || @authentication_state
          return unless @subscriptions.before_start { @authentication_state = :queued }
        end
        socket&.queue_text(SocketIOProtocol.encode_authentication(auth_params)) { start_authentication_write(socket) }
      end

      def emit_message(json:, socket: @connection.transport)
        channel_name, *messages = SocketIOProtocol.parse_json(json)
        return unless channel_name

        @log.call("Received event on #{channel_name}")
        @subscriptions.deliver(channel_name.to_sym, messages, socket)
      end

      private

      def authentication_pending?(socket)
        return false if @connection.inactive? || !@connection.transport.equal?(socket)

        deadline = @session_deadline
        deadline.is_a?(Array) && deadline[1] == :authentication && !session_deadline_elapsed?(deadline)
      end

      def start_authentication_write(socket)
        @connection.synchronize do
          return false unless @authentication_state == :queued && authentication_pending?(socket)

          @authentication_state = :sending
          true
        end
      end

      def accept_authentication_response(socket)
        @connection.synchronize do
          return false unless @authentication_state == :sending && authentication_pending?(socket)

          @authentication_state = nil
          @session_deadline = :established
          true
        end
      end

      def reject_authentication(json, socket:)
        return unless @connection.reject_authentication(socket: socket)

        error = RuntimeError.new("Authentication failed: #{json}")
        begin
          @connection.disconnect(socket: socket)
        rescue SystemCallError, IOError => e
          @log.call(e)
        ensure
          @dispatcher.notify_authentication_failure(error)
        end
      end

      def apply_setup(settings, socket)
        @connection.synchronize do
          return false if !settings || @connection.inactive? || !@connection.transport.equal?(socket)

          return false unless awaiting_setup?(@session_deadline)

          @heartbeat.setup(**settings)
          # @type var established: :established
          established = :established
          @session_deadline = authentication_deadline || established
          true
        end
      end

      def awaiting_setup?(deadline)
        return true if deadline.nil?

        deadline.is_a?(Array) && deadline[1] == :setup && !session_deadline_elapsed?(deadline)
      end

      def authentication_deadline
        [monotonic_milliseconds + RESPONSE_TIMEOUT_MS, :authentication] if @key && @secret
      end

      def session_deadline_elapsed?(deadline)
        monotonic_milliseconds >= deadline[0]
      end

      def monotonic_milliseconds = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    end
  end
end
