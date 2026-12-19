# frozen_string_literal: true

require 'forwardable'
require_relative 'channels'
require_relative 'socket_io_protocol'
require_relative 'subscription_notifications'

module Bitflyer
  module Realtime
    class SubscriptionSession # rubocop:disable Metrics/ClassLength
      AUTHENTICATION_REQUIRED = 'Private subscriptions require authentication'
      private_constant :AUTHENTICATION_REQUIRED

      def initialize(connection, registry, feeds, dispatcher, log)
        @connection = connection
        @registry = registry
        @feeds = feeds
        @dispatcher = dispatcher
        @log = log
        @notifications = SubscriptionNotifications.new(dispatcher)
        reset
      end

      extend Forwardable

      def_delegators :@notifications, :ready, :subscription_failed, :subscription_failed=

      def before_start
        @registry.lock.synchronize { yield unless @session_ready }
      end

      def channel_names = @registry.lock.synchronize { registered_channels.freeze }

      def channel_callbacks = @registry.lock.synchronize { @registry.callbacks }

      def subscribe(channel_name:, &block)
        @log.call("Subscribe #{channel_name}")
        rejected_socket, guard = @registry.lock.synchronize do
          rejected = queue_or_reject_subscription(channel_name) if @session_ready
          @registry.register(channel_name, block)
          schedule_writer(@connection.transport) if @session_ready
          [rejected, @registry.registration_guard(channel_name)] if rejected
        end
        @notifications.failure(rejected_socket, channel_name, AUTHENTICATION_REQUIRED, guard) if rejected_socket
      end

      def order_book(product_code:)
        @registry.lock.synchronize do
          @feeds.register(product_code) do |delta, snapshot|
            next unless @session_ready

            socket = @connection.transport
            @registry.queue_subscriptions([delta, snapshot], socket)
            schedule_writer(socket)
          end
        end
      end

      def unsubscribe(channel_name:)
        cancel_subscriptions do
          return unless @registry.registered?(channel_name)

          channels = [channel_name].reject { |channel| @feeds.include?(channel) || !subscription_allowed?(channel) }
          @registry.check_cancellation_capacity(channels) if @session_ready
          @registry.unregister?(channel_name)
          @dispatcher.discard_channel_callbacks(channel_name)
          channels
        end
      end

      def release_order_book(product_code:)
        cancel_subscriptions do
          channels = @feeds.channels_for(product_code)
          return unless channels

          canceled = channels.reject { |channel| @registry.registered?(channel) }
          @registry.check_cancellation_capacity(canceled) if @session_ready
          @feeds.release(product_code)
          canceled
        end
      end

      def subscribe_channels(socket: @connection.transport, authenticated: false)
        rejected, writer = @registry.lock.synchronize do
          return if !@connection.transport.equal?(socket) || @session_ready

          @session_authenticated = authenticated
          @session_ready = true
          allowed, rejected_channels = registered_channels.partition { |channel| subscription_allowed?(channel) }
          @registry.setup(allowed, socket)
          [rejected_channels.map { |channel| guarded_channel(channel) }, schedule_writer(socket)]
        end
        await_replay(writer, socket)
        rejected.each { |channel, guard| @notifications.failure(socket, channel, AUTHENTICATION_REQUIRED, guard) }
        finish_setup(socket)
      end

      def acknowledge_subscription(id, socket, &decode)
        result = @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket)

          sequence = SocketIOProtocol.subscription_sequence(id, @registry.next_subscription_sequence)
          return unless sequence

          outcome = @registry.acknowledge(sequence, &decode)
          next outcome unless outcome.is_a?(Array)

          channel, error = outcome
          update_order_book_subscription(channel, error)
          guard = @registry.registration_guard(channel) unless error.nil?
          [channel, error, guard]
        end
        return unless result
        return close_subscription_timeout(socket) unless result.is_a?(Array)

        channel, error, guard = result
        @notifications.failure(socket, channel, error, guard)
        finish_setup(socket)
      end

      def expire(socket)
        expired = @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket)

          if @registry.expire_setup_subscriptions
            :setup_timeout
          else
            return unless socket.open?

            @registry.expire_runtime_subscriptions.map do |channel|
              @feeds.invalidate_feed(channel)
              guarded_channel(channel)
            end
          end
        end
        return close_subscription_timeout(socket) if expired.is_a?(Symbol)

        expired.each do |channel, guard|
          @notifications.failure(socket, channel, SubscriptionRegistry::RUNTIME_TIMEOUT_ERROR, guard)
        end
      end

      def subscribed_callback(channel, token, socket)
        @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket) && callback_channel_ready?(channel)

          @registry.callback(channel, token)
        end
      end

      def deliver(channel, messages, socket)
        token = message_token(channel, messages, socket)
        return unless token

        messages.each { |message| @dispatcher.enqueue_callback(channel, token, message, socket) }
      end

      # Transport publication and session reset are one transaction.
      def reset_for(socket, replacement: false)
        @registry.lock.synchronize do
          return false unless replacement || @connection.transport.equal?(socket)

          yield
          @dispatcher.reset(replacement ? socket : nil)
          reset
          true
        end
      end

      def ready=(callback)
        notification = @registry.lock.synchronize { @notifications.register_ready(callback, @connection.transport) }
        notification&.call
        callback
      end

      private

      def guarded_channel(channel) = [channel, @registry.registration_guard(channel)]

      def await_replay(writer, socket)
        writer.join if writer && !Thread.current.equal?(socket&.thread)
      end

      def schedule_writer(socket)
        @registry.flush_in_background do |error|
          @log.call(error)
          socket&.close
        end
      end

      def queue_or_reject_subscription(channel_name)
        socket = @connection.transport
        return socket unless subscription_allowed?(channel_name)

        @registry.queue_subscription(channel_name, socket)
        nil
      end

      def cancel_subscriptions
        socket, expired = @connection.synchronize do
          @registry.lock.synchronize do
            channels = yield
            return if channels.empty?

            transport = @connection.transport
            expired = @registry.expire_setup_subscriptions
            unless expired
              channels.each { |channel| @registry.cancel_subscription(channel, transport, @session_ready) }
              schedule_writer(transport)
            end
            [transport, expired]
          end
        end
        return close_subscription_timeout(socket) if expired

        finish_setup(socket)
      end

      def reset
        @feeds.invalidate
        @registry.reset
        @session_authenticated = false
        @session_ready = false
        @backoff_reset = false
        @notifications.reset
      end

      def registered_channels = @feeds.channels | @registry.channels

      def message_token(channel, messages, socket)
        @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket)

          @feeds.route(channel, messages) { |delta| order_book_feed_state(channel, delta) }
          return unless callback_channel_ready?(channel)

          @registry.token(channel)
        end
      end

      def update_order_book_subscription(channel, error)
        if error.nil?
          @feeds.acknowledge_feed(channel)
        else
          @feeds.invalidate_feed(channel)
        end
      end

      def order_book_feed_state(channel, delta)
        acknowledged = @registry.acknowledged?(channel)
        return unless acknowledged || @registry.pending?(channel)
        return :ready if @registry.acknowledged?(delta)

        :staged if @registry.awaiting_acknowledgment?(delta) && (channel == delta || acknowledged)
      end

      def private_channel?(channel) = PRIVATE_CHANNEL_NAMES.include?(channel.to_s)

      def subscription_allowed?(channel) = @session_authenticated || !private_channel?(channel)

      def callback_channel_ready?(channel)
        !private_channel?(channel) || (@session_authenticated && @registry.acknowledged?(channel))
      end

      def finish_setup(socket)
        notification = @connection.synchronize do
          return if @connection.inactive?

          @registry.lock.synchronize do
            return unless @session_ready && @connection.transport.equal?(socket)

            if !@backoff_reset && @registry.setup_recovered?
              @connection.reset_backoff
              @backoff_reset = true
            end
            @notifications.mark_ready(socket) if @registry.setup_acknowledged?
          end
        end
        @notifications.enqueue_ready(socket, notification)
      end

      def close_subscription_timeout(socket)
        @log.call 'Timed out waiting for setup subscription acknowledgments'
        socket&.close
      end
    end
  end
end
