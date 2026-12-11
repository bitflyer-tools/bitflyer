# frozen_string_literal: true

require 'json'

module Bitflyer
  module Realtime
    module SocketIOProtocol
      AUTHENTICATION_ID = 0
      AUTHENTICATION_ACK = "43#{AUTHENTICATION_ID}".freeze
      SUBSCRIPTION_ACK = /\A43([1-9]\d*)\z/
      FIRST_SUBSCRIPTION_ID = AUTHENTICATION_ID + 1
      private_constant :AUTHENTICATION_ID, :FIRST_SUBSCRIPTION_ID

      def self.decode_setup(json)
        body = JSON.parse(json)
        return unless body.is_a?(Hash)

        interval_ms = body.fetch('pingInterval', 25_000)
        timeout_ms = body.fetch('pingTimeout', 60_000)
        return unless valid_heartbeat_value?(interval_ms, 1)
        return unless valid_heartbeat_value?(timeout_ms, 0)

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

      def self.acknowledge_subscription(subscriptions, id, json, socket)
        subscriptions.acknowledge_subscription(id, socket) do
          arguments = JSON.parse(json)
          [arguments.first] if arguments.is_a?(Array)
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

      def self.valid_heartbeat_value?(value, minimum)
        value.is_a?(Numeric) && value.finite? && value >= minimum
      end
      private_class_method :valid_heartbeat_value?
    end
  end
end
