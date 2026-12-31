# frozen_string_literal: true

require_relative '../json_parser'

module Bitflyer
  module Realtime
    module SocketIOProtocol
      AUTHENTICATION_ID = 0
      AUTHENTICATION_ACK = "43#{AUTHENTICATION_ID}".freeze
      SUBSCRIPTION_ACK = /\A43([1-9]\d*)\z/
      FIRST_SUBSCRIPTION_ID = AUTHENTICATION_ID + 1
      MAX_PING_INTERVAL_MS = 120_000
      MAX_PING_TIMEOUT_MS = 60_000
      private_constant :AUTHENTICATION_ID, :FIRST_SUBSCRIPTION_ID, :MAX_PING_INTERVAL_MS, :MAX_PING_TIMEOUT_MS

      def self.parse_json(json, decimal_class: nil)
        JsonParser.parse(json, decimal_class:)
      end

      # The prefix only selects the first decode. Always route by the parsed channel,
      # since names can contain escapes and registrations can change during parsing.
      def self.decode_event(json, subscriptions, decimal_class)
        name = json[/\A\s*\[\s*"([^"\\]*)"/, 1] if decimal_class
        initial_class = decimal_class if name && !subscriptions.managed_feed?(name.to_sym)
        [parse_json(json, decimal_class: initial_class), initial_class]
      end

      def self.decode_setup(json)
        body = parse_json(json)
        return unless body.is_a?(Hash)

        interval_ms = body.fetch('pingInterval', 25_000)
        timeout_ms = body.fetch('pingTimeout', 60_000)
        return unless valid_heartbeat_value?(interval_ms, 1, MAX_PING_INTERVAL_MS)
        return unless valid_heartbeat_value?(timeout_ms, 0, MAX_PING_TIMEOUT_MS)

        { interval_ms: interval_ms.to_i, timeout_ms: timeout_ms.to_i }
      end

      def self.encode_authentication(params)
        "42#{AUTHENTICATION_ID}#{['auth', params].to_json}"
      end

      def self.encode_subscription(command)
        operation, channel, sequence = command
        id = sequence + FIRST_SUBSCRIPTION_ID if sequence
        "42#{id}#{[operation, channel].to_json}"
      end

      def self.decode_acknowledgment(json, decimal_class: nil)
        arguments = parse_json(json, decimal_class:)
        arguments if arguments.is_a?(Array)
      end

      def self.authentication_succeeded?(json)
        arguments = decode_acknowledgment(json)
        !arguments.nil? && !arguments.empty? && arguments.first.nil?
      rescue JSON::ParserError
        false
      end

      def self.acknowledge_subscription(subscriptions, id, json, socket, decimal_class:)
        subscriptions.acknowledge_subscription(id, socket) do
          arguments = decode_acknowledgment(json, decimal_class:)
          [arguments.first] if arguments
        end
      end

      def self.subscription_sequence(id, next_sequence)
        if id.is_a?(String)
          last_id = (next_sequence + FIRST_SUBSCRIPTION_ID - 1).to_s
          return if id.bytesize > last_id.bytesize || (id.bytesize == last_id.bytesize && id > last_id)

          id = id.to_i
        end
        id - FIRST_SUBSCRIPTION_ID if id >= FIRST_SUBSCRIPTION_ID
      end

      def self.valid_heartbeat_value?(value, minimum, maximum)
        value.is_a?(Numeric) && value.finite? && value.between?(minimum, maximum)
      end
      private_class_method :valid_heartbeat_value?
    end
  end
end
