# frozen_string_literal: true

require 'forwardable'
require_relative 'channels'
require_relative 'websocket'

module Bitflyer
  module Realtime
    SOCKET_HOST = 'https://io.lightstream.bitflyer.com'

    class Client
      extend Forwardable

      def_delegators :@websocket_client, :ready=, :disconnected=, :subscription_failed=, :shutdown
      def_delegators :@websocket_client, :take_callback_overflow, :take_callback_startup_failure
      def_delegators :@websocket_client, :ping_interval, :ping_interval=, :ping_timeout, :ping_timeout=,
                     :last_ping_at, :last_ping_at=, :last_pong_at, :last_pong_at=
      attr_reader :websocket_client

      Realtime::CHANNEL_NAMES.each do |channel_name|
        define_method Realtime.channel_setter_name(channel_name) do |callback|
          # @type self: Client
          subscribe(channel_name, &callback)
          callback
        end
      end

      def initialize(key = nil, secret = nil, decimal_class: nil)
        @websocket_client = Bitflyer::Realtime::WebSocketClient.new(host: SOCKET_HOST, key:, secret:, decimal_class:)
      end

      def subscribe(channel_name, &)
        @websocket_client.subscribe(channel_name: channel_name.to_sym, &)
      end

      def order_book(product_code:)
        @websocket_client.order_book(product_code:)
      end

      def release_order_book(product_code:)
        @websocket_client.release_order_book(product_code:)
      end

      def unsubscribe(channel_name)
        @websocket_client.unsubscribe(channel_name: channel_name.to_sym)
      end

      def inspect = "#<#{self.class}>"
    end
  end
end
