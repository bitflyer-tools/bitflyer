# frozen_string_literal: true

require_relative 'callback_payload_size'
require_relative 'latest_notification_worker'

module Bitflyer
  module Realtime
    class CallbackDispatcher # rubocop:disable Metrics/ClassLength
      CALLBACK_QUEUE_LIMIT = 1_024
      CALLBACK_PAYLOAD_LIMIT = 8 * 1024 * 1024
      FAILURE_NOTIFICATION_QUEUE_LIMIT = 1_024
      FAILURE_NOTIFICATION_PAYLOAD_LIMIT = 8 * 1024 * 1024
      DIAGNOSTIC_LOCK = Mutex.new
      private_constant :CALLBACK_QUEUE_LIMIT, :CALLBACK_PAYLOAD_LIMIT, :FAILURE_NOTIFICATION_QUEUE_LIMIT,
                       :FAILURE_NOTIFICATION_PAYLOAD_LIMIT, :DIAGNOSTIC_LOCK

      attr_reader :disconnected

      def self.report_callback_failure
        DIAGNOSTIC_LOCK.synchronize do
          return if @diagnostic_worker&.alive?

          @diagnostic_worker = Thread.new($stdout) do |output|
            output.puts 'Realtime callback failed'
          rescue StandardError
            nil
          end
        end
      rescue ThreadError
        nil
      end

      def initialize(lock, &resolve_callback)
        @lock = lock
        @resolve_callback = resolve_callback
        @disconnect_notifications = LatestNotificationWorker.new
        @callback_queue = {}
        @callback_queue.compare_by_identity
        @pending_callbacks_by_channel = {}
        @pending_callback_counts = Hash.new(0)
        @callback_wakeup = ConditionVariable.new
        @callback_overflow = false
        clear_callback_queue
      end

      # Session transitions and channel cancellation call these with the lifecycle lock held.
      def reset(socket = nil)
        @callback_transport = socket
        clear_callback_queue
      end

      def stop
        @stopped = true
        reset
        @callback_wakeup.signal
      end

      def take_callback_overflow
        @lock.synchronize do
          overflow = @callback_overflow
          @callback_overflow = false
          overflow
        end
      end

      def enqueue_callback(channel, token, message, socket)
        bytes = market_data_size(message)
        @lock.synchronize do
          return unless active_callback_transport?(socket)
          return unless @resolve_callback.call(channel, token, socket)
          return @callback_overflow = true unless bytes && market_data_fits?(bytes)

          push_callback(:market_data, [bytes, channel, token, message, socket])
        end
      end

      def enqueue_ready(socket, &notification)
        @lock.synchronize do
          return unless active_callback_transport?(socket)

          push_callback(:ready, [0, nil, nil, notification, socket])
        end
      end

      def enqueue_failure(socket, channel, error, guard = nil, &notification)
        return if @pending_callback_counts[:subscription_failed] >= FAILURE_NOTIFICATION_QUEUE_LIMIT

        bytes = measure_callback_payload(error) { FAILURE_NOTIFICATION_PAYLOAD_LIMIT - @pending_failure_bytes }
        return unless bytes

        @lock.synchronize do
          return unless active_callback_transport?(socket)
          return unless failure_fits?(bytes)
          return if guard && !guard.call

          push_callback(:subscription_failed, [bytes, channel, nil, notification, socket])
        end
      end

      def discard_channel_callbacks(channel_name)
        @pending_callbacks_by_channel.delete(channel_name)&.each do |event|
          kind = @callback_queue.delete(event)
          release_callback_capacity(kind, event) if kind
        end
      end

      def disconnected=(callback)
        error = @lock.synchronize do
          @disconnected = callback
          if callback
            pending_error = @pending_authentication_error
            @pending_authentication_error = nil
            pending_error
          end
        end
        notify_disconnected(error, callback) if error && callback
        callback
      end

      def notify_authentication_failure(error)
        @lock.synchronize do
          @pending_authentication_error = error unless @disconnected
          dispatch_disconnected(error, @disconnected)
        end
      end

      def dispatch_disconnected(error, callback = @disconnected)
        return unless callback

        @disconnect_notifications.dispatch { notify_disconnected(error, callback) }
      end

      private

      def failure_fits?(bytes)
        @pending_callback_counts[:subscription_failed] < FAILURE_NOTIFICATION_QUEUE_LIMIT &&
          @pending_failure_bytes + bytes <= FAILURE_NOTIFICATION_PAYLOAD_LIMIT
      end

      def market_data_size(message)
        return if market_data_queue_full?

        measure_callback_payload(message) { CALLBACK_PAYLOAD_LIMIT - @pending_callback_bytes }
      end

      def market_data_fits?(bytes)
        !market_data_queue_full? && @pending_callback_bytes + bytes <= CALLBACK_PAYLOAD_LIMIT
      end

      def market_data_queue_full? = @pending_callback_counts[:market_data] >= CALLBACK_QUEUE_LIMIT

      def measure_callback_payload(message, &available_budget)
        CallbackPayloadSize.measure(message, available_budget.call) { @lock.synchronize(&available_budget) }
      end

      def push_callback(kind, event)
        start_callback_worker
        @callback_queue[event] = kind
        channel = event[1]
        (@pending_callbacks_by_channel[channel] ||= []) << event if channel
        @pending_callback_counts[kind] += 1
        adjust_payload_bytes(kind, event.first)
        @callback_wakeup.signal
      end

      def start_callback_worker
        return if @callback_worker&.alive?

        @callback_worker = Thread.new { deliver_callbacks }
      end

      def adjust_payload_bytes(kind, delta)
        return @pending_failure_bytes += delta if kind == :subscription_failed

        @pending_callback_bytes += delta
      end

      def deliver_callbacks
        loop do
          event = next_callback_event
          break unless event

          _bytes, channel, token, message, socket = event
          deliver_callback(channel, token, message, socket)
        end
      ensure
        @lock.synchronize do
          if @callback_worker.equal?(Thread.current)
            @callback_worker = nil
            start_callback_worker unless @stopped || @callback_queue.empty?
          end
        end
      end

      def next_callback_event
        @lock.synchronize do
          @callback_wakeup.wait(@lock) while @callback_queue.empty? && !@stopped
          entry = @callback_queue.shift
          next unless entry

          event, kind = entry
          unindex_callback(event)
          release_callback_capacity(kind, event)
          event
        end
      end

      def unindex_callback(event)
        channel = event[1]
        return unless channel

        pending = @pending_callbacks_by_channel.fetch(channel)
        pending.shift
        @pending_callbacks_by_channel.delete(channel) if pending.empty?
      end

      def release_callback_capacity(kind, event)
        @pending_callback_counts[kind] -= 1
        adjust_payload_bytes(kind, -event.first)
      end

      def deliver_callback(channel, token, message, socket)
        callback = @lock.synchronize do
          return unless active_callback_transport?(socket)

          @resolve_callback.call(channel, token, socket) if channel && token
        end
        token ? callback&.call(message) : message.call
      rescue StandardError
        CallbackDispatcher.report_callback_failure
      end

      def active_callback_transport?(socket)
        !@stopped && socket && @callback_transport.equal?(socket) && !socket.closed?
      end

      def clear_callback_queue
        @callback_queue.clear
        @pending_callbacks_by_channel.clear
        @pending_callback_counts.clear
        @pending_callback_bytes = 0
        @pending_failure_bytes = 0
      end

      def notify_disconnected(error, callback)
        callback.call(error)
      rescue StandardError
        report_disconnect_callback_failure
      end

      def report_disconnect_callback_failure
        warn 'Realtime disconnected callback failed'
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
