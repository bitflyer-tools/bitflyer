# frozen_string_literal: true

require 'json'
require 'openssl'
require 'securerandom'
require_relative 'socket_io_protocol'

module Bitflyer
  module Realtime
    class SocketIOSession # rubocop:disable Metrics/ClassLength
      RESPONSE_TIMEOUT_MS = 10_000
      private_constant :RESPONSE_TIMEOUT_MS

      def initialize(connection, heartbeat, subscriptions, dispatcher, credentials, log, decimal_class: nil)
        @decimal_class = decimal_class
        @connection = connection
        @heartbeat = heartbeat
        @subscriptions = subscriptions
        @dispatcher = dispatcher
        @key, @secret = credentials
        @log = log
      end

      def opened = @session_deadline = [monotonic_milliseconds + RESPONSE_TIMEOUT_MS, :setup]

      def reset
        @authentication_state = nil
        @session_deadline = :closed
      end

      def replace
        reset
        @session_deadline = nil
      end

      def handle_message(payload:, socket: @connection.transport) # rubocop:disable Metrics/CyclomaticComplexity
        return if @connection.synchronize { @connection.inactive? }

        prefix = /\A\d+/.match(payload.data)
        return unless prefix

        code = prefix[0]
        @log&.call "Received packet #{code}"

        case code
        when '0' then setup_by_response(json: prefix.post_match, socket: socket)
        when '3' then @heartbeat.receive_pong(socket: socket)
        when '41' then @connection.disconnect(socket: socket)
        when '42' then emit_message(json: prefix.post_match, socket: socket)
        when SocketIOProtocol::AUTHENTICATION_ACK then authenticated(json: prefix.post_match, socket: socket)
        when SocketIOProtocol::SUBSCRIPTION_ACK
          id = Regexp.last_match(1)
          acknowledge_subscription(id: id, json: prefix.post_match, socket: socket) if id
        end
      rescue StandardError
        nil
      end

      def setup_by_response(json:, socket: @connection.transport)
        return unless apply_setup(SocketIOProtocol.decode_setup(json), socket)

        return authenticate(socket: socket) if @key && @secret

        subscribe_channels(socket: socket)
      end

      def authenticated(json:, socket: @connection.transport)
        success = accept_authentication_response(socket, json)
        return if success.nil?
        return reject_authentication(json, socket: socket) unless success

        @log&.call 'Authenticated'
        subscribe_channels(socket: socket)
      end

      def subscribe_channels(socket: @connection.transport)
        state = @connection.synchronize { @session_deadline if active_socket?(socket) }
        return unless %i[public authenticated].include?(state)

        @subscriptions.subscribe_channels(socket: socket, authenticated: state == :authenticated)
      end

      def acknowledge_subscription(id:, json:, socket: @connection.transport)
        resolve_sequence = ->(limit) { SocketIOProtocol.subscription_sequence(id, limit) }
        @subscriptions.acknowledge_subscription(socket, resolve_sequence:) do
          SocketIOProtocol.decode_subscription_acknowledgment(json)
        end
      end

      def authentication_succeeded?(json)
        arguments = SocketIOProtocol.decode_acknowledgment(json)
        !arguments.nil? && !arguments.empty? && arguments.first.nil?
      rescue JSON::ParserError
        false
      end

      def session_expired?(socket)
        stage = @connection.synchronize do
          deadline = @session_deadline
          return false if !active_socket?(socket) || !deadline.is_a?(Array)
          return false unless session_deadline_elapsed?(deadline)

          @session_deadline = :expired
          deadline[1]
        end
        @log&.call "Timed out waiting for Socket.IO #{stage} response"
        socket.close
        true
      end

      def authenticate(socket: @connection.transport)
        @log&.call 'Authenticate'
        timestamp = Time.now.to_i
        nonce = SecureRandom.hex(16)
        signature = OpenSSL::HMAC.hexdigest(OpenSSL::Digest.new('sha256'), @secret.to_s, timestamp.to_s + nonce)
        auth_params = { api_key: @key, timestamp: timestamp, nonce: nonce, signature: signature }
        @connection.synchronize do
          return if @authentication_state || !authentication_pending?(socket)

          @authentication_state = :queued
        end
        socket&.queue_text(SocketIOProtocol.encode_authentication(auth_params)) { start_authentication_write(socket) }
      end

      def emit_message(json:, socket: @connection.transport)
        initial_class = initial_decimal_class(json)
        event = SocketIOProtocol.parse_json(json, decimal_class: initial_class)
        channel_name, *messages = Array.try_convert(event)
        return unless channel_name.is_a?(String)

        @log&.call("Received event on #{channel_name}")
        @subscriptions.deliver(channel_name.to_sym, messages, socket) do |target|
          type = @decimal_class if target == :callback
          initial_class == type ? messages : SocketIOProtocol.parse_json(json, decimal_class: type).drop(1)
        end
      end

      private

      # Route by the parsed channel since names can contain escapes and registrations can change during parsing.
      def initial_decimal_class(json)
        name = SocketIOProtocol.event_channel_hint(json) if @decimal_class
        @decimal_class if name && !@subscriptions.managed_feed?(name.to_sym)
      end

      def active_socket?(socket) = !@connection.inactive? && @connection.transport.equal?(socket)

      def authentication_pending?(socket)
        return false unless active_socket?(socket)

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

      def accept_authentication_response(socket, json)
        @connection.synchronize do
          return unless @authentication_state == :sending && authentication_pending?(socket)

          success = authentication_succeeded?(json)
          @authentication_state = nil
          @session_deadline = success ? :authenticated : :closed
          success
        end
      end

      def reject_authentication(json, socket:)
        return unless @connection.reject_authentication(socket: socket)

        error = RuntimeError.new("Authentication failed: #{json}")
        begin
          @connection.disconnect(socket: socket)
        rescue SystemCallError, IOError => e
          @log&.call(e)
        ensure
          @dispatcher.notify_authentication_failure(error)
        end
      end

      def apply_setup(settings, socket)
        @connection.synchronize do
          return false unless settings && active_socket?(socket) && awaiting_setup?(@session_deadline)

          @heartbeat.setup(**settings)
          @session_deadline = session_after_setup
          true
        end
      end

      def awaiting_setup?(deadline)
        return true if deadline.nil?

        deadline.is_a?(Array) && deadline[1] == :setup && !session_deadline_elapsed?(deadline)
      end

      def session_after_setup
        @key && @secret ? [monotonic_milliseconds + RESPONSE_TIMEOUT_MS, :authentication] : :public
      end

      def session_deadline_elapsed?(deadline) = monotonic_milliseconds >= deadline[0]

      def monotonic_milliseconds = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    end
  end
end
