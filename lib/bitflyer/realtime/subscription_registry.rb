# frozen_string_literal: true

require_relative 'pending_subscriptions'
require_relative 'subscription_command_queue'

module Bitflyer
  module Realtime
    class SubscriptionRegistry # rubocop:disable Metrics/ClassLength
      RUNTIME_TIMEOUT_ERROR = 'Timed out waiting for subscription acknowledgment'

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
        @failure_tokens = {}
        @writer_generation = Object.new
        @subscription_writer = nil
        @commands = SubscriptionCommandQueue.new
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

      def awaiting_acknowledgment?(channel) = subscription_state(channel) == :started

      def subscription_state(channel)
        acknowledged?(channel) ? :acknowledged : @pending.by_channel(channel)&.state
      end

      def token(channel)
        @subscription_tokens[channel] if @channel_callbacks[channel]
      end

      def registration_guard(channel)
        token = @failure_tokens[channel] ||= Object.new
        -> { @lock.synchronize { @failure_tokens[channel].equal?(token) } }
      end

      def invalidate_failures(channel) = @failure_tokens.delete(channel)

      def callback(channel, token)
        @channel_callbacks[channel] if @subscription_tokens[channel].equal?(token)
      end

      def setup(channels, socket, &on_error)
        additions = new_channels(channels)
        writer = start_writer(&on_error) if on_error && !additions.empty?
        @commands.replay(additions, socket) { |channel| @pending.enqueue(channel) }
        @pending.mark_setup
        writer
      end

      def acknowledge(id)
        pending = @pending.by_id(id)
        return unless pending&.started?
        return :expired if expire_setup_subscriptions

        channel = pending.channel
        return record_runtime_timeout(channel) if @pending.expire_runtime_request(channel)

        acknowledgment = yield
        return unless acknowledgment

        error = acknowledgment.first
        @pending.remove(channel)
        record_subscription_result(id, channel, error)
        [channel, error]
      end

      def expire_runtime_subscriptions
        @pending.expire_runtime.map { |channel| record_runtime_timeout(channel) }
      end

      def queue_subscription(channel, socket)
        queue_subscriptions([channel], socket)
      end

      def queue_subscriptions(channels, socket, &on_error)
        additions = new_channels(channels)
        schedule = -> { start_writer(&on_error) } if on_error
        @commands.subscribe(additions, socket, pending_count: @pending.size, before_enqueue: schedule) do |channel|
          @pending.enqueue(channel)
        end
      end

      def cancel_subscriptions(channels, socket, &on_error)
        channels = channels.uniq
        ids = channels.filter_map { |channel| @pending.by_channel(channel)&.id }
        unsubscribes = channels.select { |channel| unsubscribe_required?(channel) }
        @commands.cancel(ids, unsubscribes, socket) { start_writer(&on_error) if on_error }
        channels.each { |channel| clear_subscription(channel) }
      end

      # Called under the session lock so enqueueing and scheduling are atomic.
      def flush_in_background(&)
        start_writer(&) unless @commands.empty?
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

      def unsubscribe_required?(channel)
        awaiting_acknowledgment?(channel) || acknowledged?(channel) || @timed_out_subscriptions.key?(channel)
      end

      def clear_subscription(channel)
        @pending.remove(channel)
        @acknowledged_subscriptions.delete(channel)
        @rejected_setup_channels.delete(channel)
        @timed_out_subscriptions.delete(channel)
      end

      def new_channels(channels)
        channels.uniq.reject { |channel| acknowledged?(channel) || pending?(channel) }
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

          while (queued = @commands.shift)
            socket, command, id = queued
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

      def record_runtime_timeout(channel)
        @timed_out_subscriptions[channel] = true
        [channel, RUNTIME_TIMEOUT_ERROR]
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
