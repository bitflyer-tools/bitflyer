# frozen_string_literal: true

require_relative 'pending_subscriptions'

module Bitflyer
  module Realtime
    class SubscriptionCapacityError < RuntimeError; end

    class SubscriptionRegistry # rubocop:disable Metrics/ClassLength
      COMMAND_LIMIT = 1_024
      RUNTIME_TIMEOUT_ERROR = 'Timed out waiting for subscription acknowledgment'
      private_constant :COMMAND_LIMIT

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
        @writer_generation = Object.new
        @subscription_writer = nil
        @subscription_commands = {}
        @pending = PendingSubscriptions.new { monotonic_milliseconds }
        @acknowledged_subscriptions = {}
        @timed_out_subscriptions = {}
        @subscription_rejected = false
        @rejected_setup_channels = {}
        @setup_expired = false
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

      def next_subscription_sequence = @pending.next_sequence
      def pending?(channel) = !@pending.by_channel(channel).nil?

      def awaiting_acknowledgment?(channel)
        !!@pending.by_channel(channel)&.started?
      end

      def token(channel)
        @subscription_tokens[channel] if @channel_callbacks[channel]
      end

      def registration_guard(channel)
        token = @subscription_tokens[channel]
        -> { @lock.synchronize { @subscription_tokens[channel].equal?(token) } } if token
      end

      def callback(channel, token)
        @channel_callbacks[channel] if @subscription_tokens[channel].equal?(token)
      end

      def setup(channels, socket)
        # Replay existing registrations even if their count exceeds the runtime limit.
        channels.each { |channel| enqueue_subscription(channel, socket) unless subscribed_or_pending?(channel) }
        @pending.mark_setup
      end

      def acknowledge(id)
        pending = @pending.by_id(id)
        return unless pending&.started?
        return :expired if expire_setup_subscriptions

        channel = pending.channel
        if @pending.expire_runtime_request(channel)
          @timed_out_subscriptions[channel] = true
          return [channel, RUNTIME_TIMEOUT_ERROR]
        end

        acknowledgment = yield
        return unless acknowledgment

        error = acknowledgment.first
        @pending.remove(channel)
        record_subscription_result(id, channel, error)
        [channel, error]
      end

      def expire_runtime_subscriptions
        @pending.expire_runtime.each { |channel| @timed_out_subscriptions[channel] = true }
      end

      def queue_subscription(channel, socket)
        queue_subscriptions([channel], socket)
      end

      def queue_subscriptions(channels, socket, &on_error)
        additions = channels.uniq.reject { |channel| subscribed_or_pending?(channel) }
        check_capacity(@subscription_commands.size, additions.size)
        check_capacity(@pending.size, additions.size)
        start_writer(&on_error) if on_error && !additions.empty?
        additions.each { |channel| enqueue_subscription(channel, socket) }
      end

      def cancel_subscriptions(channels, socket, &on_error)
        decisions, unsubscribes = plan_cancellation(channels)
        # The writer cannot take commands until the session releases the lock.
        start_writer(&on_error) if on_error && !unsubscribes.empty?
        decisions.each { |channel, queued_id, _| clear_subscription(channel, queued_id) }
        unsubscribes.each do |channel|
          @subscription_commands[Object.new] = [socket, [:unsubscribe, channel, nil]]
        end
      end

      # Called under the session lock so enqueueing and scheduling are atomic.
      def flush_in_background(&)
        start_writer(&) unless @subscription_commands.empty?
      end

      def expire_setup_subscriptions
        @setup_expired = true if @pending.expire_setup
      end

      def setup_acknowledged?
        !@subscription_rejected && setup_recovered?
      end

      def setup_recovered?
        !@setup_expired && !@pending.setup_pending? && @rejected_setup_channels.empty?
      end

      private

      def start_writer(&on_error)
        return if @subscription_writer

        generation = @writer_generation
        @subscription_writer = Thread.new do
          flush(generation)
        rescue StandardError => e
          on_error.call(e)
        end
      end

      def plan_cancellation(channels)
        decisions = channels.uniq.map { |channel| cancellation(channel) }
        unsubscribes = decisions.filter_map { |channel, _, unsubscribe| channel if unsubscribe }
        removed = decisions.count { |_, queued_id, _| queued_id }
        check_capacity(@subscription_commands.size, unsubscribes.size - removed)
        [decisions, unsubscribes]
      end

      def cancellation(channel)
        pending = @pending.by_channel(channel)
        queued_id = pending.id if pending && @subscription_commands.key?(pending.id)
        unsubscribe = pending&.started? || acknowledged?(channel) ||
                      @timed_out_subscriptions.key?(channel)
        [channel, queued_id, unsubscribe]
      end

      def clear_subscription(channel, queued_id)
        @pending.remove(channel)
        @acknowledged_subscriptions.delete(channel)
        @rejected_setup_channels.delete(channel)
        @timed_out_subscriptions.delete(channel)
        @subscription_commands.delete(queued_id) if queued_id
      end

      def check_capacity(size, growth)
        return if growth <= 0 || size + growth <= COMMAND_LIMIT

        raise SubscriptionCapacityError, "Pending subscription command limit reached (#{COMMAND_LIMIT})"
      end

      def subscribed_or_pending?(channel)
        acknowledged?(channel) || pending?(channel)
      end

      def enqueue_subscription(channel, socket)
        id = @pending.enqueue(channel)
        @subscription_commands[id] = [socket, [:subscribe, channel, id]]
      end

      def flush(generation)
        # Dispatch can invoke the close handler, which also takes the session mutex.
        while (entry = take_subscription_command(generation))
          socket, command, before_write = entry
          @dispatch.call(socket, command, before_write)
        end
      rescue StandardError
        @lock.synchronize { @subscription_writer = nil if generation.equal?(@writer_generation) }
        raise
      end

      def take_subscription_command(generation)
        @lock.synchronize do
          return unless generation.equal?(@writer_generation)

          while (queued = @subscription_commands.shift)
            socket, command = queued.last
            id = command.last
            return [socket, command, nil] unless id
            next unless @pending.by_id(id)

            return [socket, command, -> { begin_subscription_write?(generation, id) }]
          end
          @subscription_writer = nil
          nil
        end
      end

      def begin_subscription_write?(generation, id)
        @lock.synchronize do
          generation.equal?(@writer_generation) && @pending.start_write?(id)
        end
      end

      def record_subscription_result(id, channel, error)
        if error.nil?
          @acknowledged_subscriptions[channel] = true
          @rejected_setup_channels.delete(channel)
        elsif @pending.setup?(id)
          @subscription_rejected = true
          @rejected_setup_channels[channel] = true
        end
      end

      def monotonic_milliseconds
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      end
    end
  end
end
