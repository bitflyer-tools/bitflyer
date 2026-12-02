# frozen_string_literal: true

module Bitflyer
  module Realtime
    class SubscriptionNotifications
      attr_reader :ready
      attr_accessor :subscription_failed

      def initialize(dispatcher)
        @dispatcher = dispatcher
        reset
      end

      def reset = @state = :pending

      def register_ready(callback, socket)
        @ready = callback
        take_ready(socket)
      end

      def mark_ready(socket)
        if @state == :pending
          yield
          @state = :ready
        end
        take_ready(socket)
      end

      def enqueue_ready(socket, callback)
        @dispatcher.enqueue_ready(socket) { callback.call } if callback
      end

      def failure(socket, channel, error)
        callback = @subscription_failed
        return if error.nil? || !callback

        @dispatcher.enqueue_failure(socket, error) { callback.call(channel, error) }
      end

      private

      def take_ready(socket)
        return unless @state == :ready && @ready
        return if socket&.closed?

        @state = :notified
        @ready
      end
    end
  end
end
