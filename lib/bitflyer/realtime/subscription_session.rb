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

      def channel_names = @registry.lock.synchronize { registered_channels.freeze }

      def channel_callbacks = @registry.lock.synchronize { @registry.callbacks }

      def subscribe(channel_name:, &block)
        @log.call("Subscribe #{channel_name}")
        rejected_socket, guard = @registry.lock.synchronize do
          rejected = queue_or_reject_subscription(channel_name) if @session_ready
          @registry.register(channel_name, block)
          [rejected, @registry.registration_guard(channel_name)] if rejected
        end
        @notifications.failure(rejected_socket, channel_name, AUTHENTICATION_REQUIRED, guard) if rejected_socket
      end

      def order_book(product_code:)
        @registry.lock.synchronize do
          @feeds.register(product_code) do |delta, snapshot|
            schedule_subscriptions([delta, snapshot], @connection.transport) if @session_ready
          end
        end
      end

      def unsubscribe(channel_name:)
        cancel_subscriptions do
          return unless @registry.registered?(channel_name)

          channels = [channel_name].reject { |channel| @feeds.include?(channel) || !subscription_allowed?(channel) }
          [channels, lambda {
            @registry.unregister?(channel_name)
            discard_callbacks(channel_name)
          }]
        end
      end

      def release_order_book(product_code:)
        cancel_subscriptions do
          channels = @feeds.channels_for(product_code)
          return unless channels

          canceled = channels.reject { |channel| @registry.registered?(channel) }
          [canceled, lambda {
            @feeds.release(product_code)
            canceled.each { |channel| discard_callbacks(channel) }
          }]
        end
      end

      def subscribe_channels(socket:, authenticated:)
        replay = start_replay(socket, authenticated)
        return unless replay

        rejected, writer = replay
        await_replay(writer, socket)
        rejected.each { |channel, guard| @notifications.failure(socket, channel, AUTHENTICATION_REQUIRED, guard) }
        finish_setup(socket)
      end

      def acknowledge_subscription(id, socket, &decode)
        processed = process_subscription_results(socket) do
          sequence = SocketIOProtocol.subscription_sequence(id, @registry.next_subscription_sequence)
          return unless sequence

          outcome = @registry.acknowledge(sequence, &decode)
          return unless outcome

          outcome.is_a?(Array) ? [outcome] : outcome
        end
        finish_setup(socket) if processed
      end

      def expire(socket)
        process_subscription_results(socket) do
          next :expired if @registry.expire_setup_subscriptions
          return unless socket.open?

          @registry.expire_runtime_subscriptions
        end
      end

      def subscribed_callback(channel, token, socket)
        @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket) && callback_channel_ready?(channel)

          @registry.callback(channel, token)
        end
      end

      def managed_feed?(channel) = @registry.lock.synchronize { @feeds.include?(channel) }

      def deliver(channel, messages, socket, &)
        token = message_token(channel, messages, socket, &)
        return unless token

        messages = yield(:callback) if block_given?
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
        @dispatcher.invoke_callback { notification.call } if notification
        callback
      end

      private

      def guarded_channel(channel) = [channel, @registry.registration_guard(channel)]

      def await_replay(writer, socket)
        writer.join if writer && !Thread.current.equal?(socket&.thread)
      end

      def start_replay(socket, authenticated)
        @registry.lock.synchronize do
          return if !@connection.transport.equal?(socket) || @session_ready

          allowed, rejected = registered_channels.partition { |channel| subscription_allowed?(channel, authenticated) }
          writer = @registry.setup(allowed, socket, &writer_error_handler(socket))
          @session_authenticated = authenticated
          @session_ready = true
          [rejected.map { |channel| guarded_channel(channel) }, writer]
        end
      rescue ThreadError => e
        writer_error_handler(socket).call(e)
        nil
      end

      def writer_error_handler(socket)
        lambda do |error|
          @log.call(error)
          socket&.close
        end
      end

      def queue_or_reject_subscription(channel_name)
        socket = @connection.transport
        return socket unless subscription_allowed?(channel_name)

        schedule_subscriptions([channel_name], socket)
        nil
      end

      def schedule_subscriptions(channels, socket)
        @registry.queue_subscriptions(channels, socket, &writer_error_handler(socket))
      end

      def discard_callbacks(channel)
        managed = @feeds.include?(channel)
        @registry.invalidate_failures(channel) unless managed
        @dispatcher.discard_channel_callbacks(channel, keep_failures: managed)
      end

      def cancel_subscriptions
        socket, expired = @connection.synchronize do
          @registry.lock.synchronize do
            channels, remove_registration = yield
            transport = @connection.transport
            expired = !channels.empty? && @registry.expire_setup_subscriptions
            if @session_ready && !expired
              @registry.cancel_subscriptions(channels, transport, &writer_error_handler(transport))
            end
            remove_registration.call
            return if channels.empty?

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

          messages = yield(:book) if @feeds.include?(channel) && block_given?
          @feeds.route(channel, messages) { |feed| @registry.subscription_state(feed) }
          return unless callback_channel_ready?(channel)

          @registry.token(channel)
        end
      end

      def process_subscription_results(socket)
        results = @registry.lock.synchronize do
          return unless @connection.transport.equal?(socket)

          outcomes = yield
          next :expired if outcomes.is_a?(Symbol)

          outcomes.map do |channel, error|
            update_order_book_subscription(channel, error)
            guard = @registry.registration_guard(channel) unless error.nil?
            [channel, error, guard]
          end
        end
        if results.is_a?(Symbol)
          close_subscription_timeout(socket)
          return false
        end

        results.each { |channel, error, guard| @notifications.failure(socket, channel, error, guard) }
        true
      end

      def update_order_book_subscription(channel, error)
        if error.nil?
          @feeds.acknowledge_feed(channel)
        else
          @feeds.invalidate_feed(channel)
        end
      end

      def private_channel?(channel) = PRIVATE_CHANNEL_NAMES.include?(channel.name)

      def subscription_allowed?(channel, authenticated = @session_authenticated)
        authenticated || !private_channel?(channel)
      end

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
