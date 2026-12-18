# frozen_string_literal: true

module Bitflyer
  module Realtime
    class SubscriptionCapacityError < RuntimeError; end

    class SubscriptionRegistry # rubocop:disable Metrics/ClassLength
      COMMAND_LIMIT = 1_024
      ACK_TIMEOUT_MS = 10_000
      RUNTIME_TIMEOUT_ERROR = 'Timed out waiting for subscription acknowledgment'
      private_constant :COMMAND_LIMIT, :ACK_TIMEOUT_MS

      attr_reader :lock, :next_subscription_sequence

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
        @next_subscription_sequence = 0
        @setup_subscription_limit = 0
        @pending_setup_subscription_count = 0
        @pending_subscriptions = {}
        @pending_subscription_ids = {}
        @runtime_subscription_deadlines = {}
        @acknowledged_subscriptions = {}
        @timed_out_subscriptions = {}
        @subscription_ack_deadline = nil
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

      def pending?(channel) = @pending_subscription_ids.key?(channel)

      def awaiting_acknowledgment?(channel)
        id = @pending_subscription_ids[channel]
        !id.nil? && @pending_subscriptions.fetch(id).last != :queued
      end

      def token(channel)
        @subscription_tokens[channel] if @channel_callbacks[channel]
      end

      def callback(channel, token)
        @channel_callbacks[channel] if @subscription_tokens[channel].equal?(token)
      end

      def setup(channels, socket)
        # Replay existing registrations even if their count exceeds the runtime limit.
        channels.each { |channel| enqueue_subscription(channel, socket) unless subscribed_or_pending?(channel) }
        @setup_subscription_limit = @next_subscription_sequence
        @pending_setup_subscription_count = @pending_subscriptions.size
        @subscription_ack_deadline = monotonic_milliseconds + ACK_TIMEOUT_MS if setup_subscriptions_pending?
      end

      def acknowledge(id)
        pending = @pending_subscriptions[id]
        return unless pending && pending.last != :queued
        return :expired if expire_setup_subscriptions

        channel = pending.first
        if (deadline = @runtime_subscription_deadlines[channel]) && monotonic_milliseconds >= deadline
          timeout_subscription(channel)
          return [channel, RUNTIME_TIMEOUT_ERROR]
        end

        acknowledgment = yield
        return unless acknowledgment

        error = acknowledgment.first
        remove_pending_subscription(channel)
        record_subscription_result(id, channel, error)
        [channel, error]
      end

      def expire_runtime_subscriptions
        now = monotonic_milliseconds
        expired = @runtime_subscription_deadlines.filter_map do |channel, deadline|
          channel if now >= deadline
        end
        expired.each { |channel| timeout_subscription(channel) }
        expired
      end

      def queue_subscription(channel, socket)
        queue_subscriptions([channel], socket)
      end

      def queue_subscriptions(channels, socket)
        additions = channels.uniq.reject { |channel| subscribed_or_pending?(channel) }
        check_capacity(@subscription_commands.size, additions.size)
        check_capacity(@pending_subscriptions.size, additions.size)
        additions.each { |channel| enqueue_subscription(channel, socket) }
      end

      def schedule_subscriptions(channels, socket)
        first_id = @next_subscription_sequence
        queue_subscriptions(channels, socket)
        begin
          yield
        rescue StandardError
          (first_id...@next_subscription_sequence).each do |id|
            @subscription_commands.delete(id)
            remove_pending_subscription(@pending_subscriptions.fetch(id).first)
          end
          @next_subscription_sequence = first_id
          raise
        end
      end

      def check_cancellation_capacity(channels)
        return if setup_deadline_reached?

        growth = channels.sum do |channel|
          queued_id, unsubscribe = cancellation(channel)
          (unsubscribe ? 1 : 0) - (queued_id ? 1 : 0)
        end
        check_capacity(@subscription_commands.size, growth)
      end

      def cancel_subscription(channel, socket, session_ready)
        queued_id, unsubscribe = cancellation(channel)
        remove_pending_subscription(channel)
        @acknowledged_subscriptions.delete(channel)
        @rejected_setup_channels.delete(channel)
        @timed_out_subscriptions.delete(channel)
        @subscription_commands.delete(queued_id) if queued_id
        return unless session_ready && unsubscribe

        @subscription_commands[Object.new] = [socket, [:unsubscribe, channel, nil]]
      end

      # Called under the session lock so enqueueing and scheduling are atomic.
      def flush_in_background(&on_error)
        return if @subscription_writer || @subscription_commands.empty?

        generation = @writer_generation
        @subscription_writer = Thread.new do
          flush(generation)
        rescue StandardError => e
          on_error.call(e)
        end
      end

      def expire_setup_subscriptions
        return unless setup_deadline_reached?

        @subscription_ack_deadline = nil
        @setup_expired = true
        @pending_setup_subscription_count = 0
        @pending_subscriptions.clear
        @pending_subscription_ids.clear
        @runtime_subscription_deadlines.clear
        true
      end

      def setup_acknowledged?
        !@subscription_rejected && setup_recovered?
      end

      def setup_recovered?
        !@setup_expired && !setup_subscriptions_pending? && @rejected_setup_channels.empty?
      end

      private

      def cancellation(channel)
        id = @pending_subscription_ids[channel]
        queued_id = id if id && @subscription_commands.key?(id)
        pending = @pending_subscriptions[id] if id
        unsubscribe = (pending && pending.last != :queued) || acknowledged?(channel) ||
                      @timed_out_subscriptions.key?(channel)
        [queued_id, unsubscribe]
      end

      def timeout_subscription(channel)
        remove_pending_subscription(channel)
        @timed_out_subscriptions[channel] = true
      end

      def check_capacity(size, growth)
        return if growth <= 0 || size + growth <= COMMAND_LIMIT

        raise SubscriptionCapacityError, "Pending subscription command limit reached (#{COMMAND_LIMIT})"
      end

      def subscribed_or_pending?(channel)
        @acknowledged_subscriptions.key?(channel) || @pending_subscription_ids.key?(channel)
      end

      def enqueue_subscription(channel, socket)
        id = @next_subscription_sequence
        @next_subscription_sequence += 1
        @pending_subscriptions[id] = [channel, :queued]
        @pending_subscription_ids[channel] = id
        @subscription_commands[id] = [socket, [:subscribe, channel, id]]
      end

      def setup_deadline_reached?
        deadline = @subscription_ack_deadline
        !!(deadline && monotonic_milliseconds >= deadline && setup_subscriptions_pending?)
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
            next unless @pending_subscriptions.key?(id)

            return [socket, command, -> { begin_subscription_write?(generation, id) }]
          end
          @subscription_writer = nil
          nil
        end
      end

      def begin_subscription_write?(generation, id)
        @lock.synchronize do
          return false unless generation.equal?(@writer_generation)

          pending = @pending_subscriptions[id]
          return false unless pending && pending.last == :queued

          if id >= @setup_subscription_limit
            @runtime_subscription_deadlines[pending.first] = monotonic_milliseconds + ACK_TIMEOUT_MS
          end
          pending[1] = nil
          true
        end
      end

      def record_subscription_result(id, channel, error)
        if error.nil?
          @acknowledged_subscriptions[channel] = true
          @rejected_setup_channels.delete(channel)
        elsif id < @setup_subscription_limit
          @subscription_rejected = true
          @rejected_setup_channels[channel] = true
        end
      end

      def remove_pending_subscription(channel)
        id = @pending_subscription_ids.delete(channel)
        return unless id

        @pending_subscriptions.delete(id)
        @runtime_subscription_deadlines.delete(channel)
        @pending_setup_subscription_count -= 1 if id < @setup_subscription_limit
      end

      def setup_subscriptions_pending? = @pending_setup_subscription_count.positive?

      def monotonic_milliseconds
        Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
      end
    end
  end
end
