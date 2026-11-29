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

      def self.encode_authentication(params)
        "42#{AUTHENTICATION_ID}#{['auth', params].to_json}"
      end

      def self.encode_subscription(command)
        operation, channel, sequence = command
        id = sequence + FIRST_SUBSCRIPTION_ID if sequence
        "42#{id}#{[operation, channel].to_json}"
      end

      def self.decode_subscription_ack(id, json)
        return if id < FIRST_SUBSCRIPTION_ID

        arguments = JSON.parse(json)
        [id - FIRST_SUBSCRIPTION_ID, arguments.first] if arguments.is_a?(Array)
      end
    end
  end
end
