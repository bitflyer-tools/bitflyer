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
        @state = :ready if @state == :pending
        take_ready(socket)
      end

      def enqueue_ready(socket, callback)
        @dispatcher.enqueue_ready(socket) { callback.call } if callback
      end

      def failure(socket, channel, error, guard = nil)
        callback = @subscription_failed
        return if error.nil? || !callback

        @dispatcher.enqueue_failure(socket, channel, error, guard) do
          callback.call(channel, error) unless guard && !guard.call
        end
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
