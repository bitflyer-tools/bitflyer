# frozen_string_literal: true

module Bitflyer
  module Realtime
    class SubscriptionRegistry # rubocop:disable Metrics/ClassLength
      ACK_TIMEOUT_MS = 10_000
      RUNTIME_TIMEOUT_ERROR = 'Timed out waiting for subscription acknowledgment'
      private_constant :ACK_TIMEOUT_MS

      attr_reader :lock

      def initialize(&dispatch)
        @dispatch = dispatch
        @lock = Mutex.new
        @channel_callbacks = {}
        @subscription_tokens = {}
        reset
      end

      # The session lock covers registry updates and changes to the associated transport.
      def reset
        @subscription_writer = Mutex.new
        @subscription_commands = {}
        @next_subscription_sequence = 0
        @setup_subscription_limit = 0
        @pending_setup_subscription_count = 0
        @pending_subscriptions = {}
        @pending_subscription_ids = {}
        @acknowledged_subscriptions = {}
        @subscription_ack_deadline = nil
        @subscription_rejected = false
      end

      def channels = @channel_callbacks.keys
      def callbacks = @channel_callbacks.dup.freeze
      def registered?(channel) = @channel_callbacks.key?(channel)

      def register(channel, callback)
        @subscription_tokens[channel] ||= Object.new
        @channel_callbacks[channel] = callback
      end

      def unregister?(channel)
        return false unless registered?(channel)

        @channel_callbacks.delete(channel)
        @subscription_tokens.delete(channel)
        true
      end

      def acknowledged?(channel) = @acknowledged_subscriptions.key?(channel)

      def token(channel)
        @subscription_tokens[channel] if @channel_callbacks[channel]
      end

      def callback(channel, token)
        @channel_callbacks[channel] if @subscription_tokens[channel].equal?(token)
      end

      def setup(channels, socket)
        channels.each { |channel| queue_subscription(channel, socket) }
        @setup_subscription_limit = @next_subscription_sequence
        @pending_setup_subscription_count = @pending_subscriptions.size
        @subscription_ack_deadline = monotonic_milliseconds + ACK_TIMEOUT_MS if setup_subscriptions_pending?
      end

      def acknowledge(id)
        pending = @pending_subscriptions[id]
        return unless pending && pending.last != :queued
        return :expired if expire_setup_subscriptions

        channel, deadline = pending
        return timeout_runtime_subscription(channel) if runtime_deadline_expired?(deadline, monotonic_milliseconds)

        acknowledgment = yield
        return unless acknowledgment

        error = acknowledgment.first
        remove_pending_subscription(channel)
        record_subscription_result(id, channel, error)
        [channel, error]
      end

      def expire_runtime_subscriptions
        now = monotonic_milliseconds
        expired = @pending_subscriptions.values.filter_map do |channel, deadline|
          channel if runtime_deadline_expired?(deadline, now)
        end
        expired.each { |channel| remove_pending_subscription(channel) }
        expired
      end

      def queue_subscription(channel, socket)
        return if @acknowledged_subscriptions.key?(channel)
        return if @pending_subscription_ids.key?(channel)

        id = @next_subscription_sequence
        @next_subscription_sequence += 1
        @pending_subscriptions[id] = [channel, :queued]
        @pending_subscription_ids[channel] = id
        @subscription_commands[id] = [socket, [:subscribe, channel, id]]
      end

      def cancel_subscription(channel, socket, session_ready)
        id = @pending_subscription_ids[channel]
        remove_pending_subscription(channel)
        @acknowledged_subscriptions.delete(channel)
        return if id && @subscription_commands.delete(id)
        return unless session_ready

        @subscription_commands[Object.new] = [socket, [:unsubscribe, channel, nil]]
      end

      def flush_in_background(&on_error)
        # Capture the writer while the caller holds the session lock.
        writer = @subscription_writer
        Thread.new do
          flush(writer)
        rescue StandardError => e
          on_error.call(e)
        end
      end

      def flush(writer = @subscription_writer)
        return unless writer.try_lock

        begin
          # Dispatch can invoke the close handler, which also takes the session mutex.
          while (entry = take_subscription_command(writer))
            socket, command = entry
            @dispatch.call(socket, command)
          end
        ensure
          writer.unlock if writer.owned?
        end
      end

      def expire_setup_subscriptions
        deadline = @subscription_ack_deadline
        return unless deadline && monotonic_milliseconds >= deadline && setup_subscriptions_pending?

        @subscription_ack_deadline = nil
        @subscription_rejected = true
        @pending_setup_subscription_count = 0
        @pending_subscriptions.clear
        @pending_subscription_ids.clear
        true
      end

      def setup_acknowledged?
        !@subscription_rejected && !setup_subscriptions_pending?
      end

      private

      def runtime_deadline_expired?(deadline, now)
        deadline.is_a?(Integer) && now >= deadline
      end

      def timeout_runtime_subscription(channel)
        remove_pending_subscription(channel)
        [channel, RUNTIME_TIMEOUT_ERROR]
      end

      def take_subscription_command(writer)
        @lock.synchronize do
          return unless writer.equal?(@subscription_writer)

          while (queued = @subscription_commands.shift)
            entry = queued.last
            id = entry.last.last
            return entry if !id || begin_subscription_dispatch?(id)
          end
          writer.unlock
          nil
        end
      end

      def begin_subscription_dispatch?(id)
        pending = @pending_subscriptions[id]
        return false unless pending && pending.last == :queued

        deadline = monotonic_milliseconds + ACK_TIMEOUT_MS if id >= @setup_subscription_limit
        pending[1] = deadline
        true
      end

      def record_subscription_result(id, channel, error)
        if error.nil?
          @acknowledged_subscriptions[channel] = true
        elsif id < @setup_subscription_limit
          @subscription_rejected = true
        end
      end

      def remove_pending_subscription(channel)
        id = @pending_subscription_ids.delete(channel)
        return unless id

        @pending_subscriptions.delete(id)
        @pending_setup_subscription_count -= 1 if id < @setup_subscription_limit
      end

      def setup_subscriptions_pending? = @pending_setup_subscription_count.positive?

      def monotonic_milliseconds
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      end
    end
  end
end
