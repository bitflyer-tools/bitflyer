# frozen_string_literal: true

require_relative 'callback_payload_size'
require_relative 'callback_queue'
require_relative 'latest_notification_worker'

module Bitflyer
  module Realtime
    class CallbackDispatcher # rubocop:disable Metrics/ClassLength
      DIAGNOSTIC_LOCK = Mutex.new
      private_constant :DIAGNOSTIC_LOCK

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
        @callback_queue = CallbackQueue.new
        @callback_wakeup = ConditionVariable.new
        @callback_overflow = false
      end

      # Session transitions and channel cancellation call these with the lifecycle lock held.
      def reset(socket = nil)
        @callback_transport = socket
        @callback_queue.clear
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
        bytes = payload_size(:market_data, message)
        @lock.synchronize do
          return unless active_callback_transport?(socket)
          return unless @resolve_callback.call(channel, token, socket)
          return @callback_overflow = true unless bytes && @callback_queue.fits?(:market_data, bytes)

          push_callback(CallbackQueue::Entry.new(kind: :market_data, bytes:, channel:, token:, message:, socket:))
        end
      end

      def enqueue_ready(socket, &notification)
        @lock.synchronize do
          return unless active_callback_transport?(socket)

          push_callback(CallbackQueue::Entry.new(kind: :ready, bytes: 0, message: notification, socket:))
        end
      end

      def enqueue_failure(socket, channel, error, guard = nil, &notification)
        bytes = payload_size(:subscription_failed, error)
        return unless bytes

        @lock.synchronize do
          return unless active_callback_transport?(socket)
          return unless @callback_queue.fits?(:subscription_failed, bytes)
          return if guard && !guard.call

          push_callback(CallbackQueue::Entry.new(kind: :subscription_failed, bytes:, channel:,
                                                 message: notification, socket:))
        end
      end

      def discard_channel_callbacks(channel_name)
        @callback_queue.discard_channel(channel_name)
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

      def payload_size(kind, message)
        return if @callback_queue.full?(kind)

        measure_callback_payload(message) { @callback_queue.available_bytes(kind) }
      end

      def measure_callback_payload(message, &available_budget)
        CallbackPayloadSize.measure(message, available_budget.call) { @lock.synchronize(&available_budget) }
      end

      def push_callback(entry)
        start_callback_worker
        @callback_queue.push(entry)
        @callback_wakeup.signal
      end

      def start_callback_worker
        return if @callback_worker&.alive?

        @callback_worker = Thread.new { deliver_callbacks }
      end

      def deliver_callbacks
        loop do
          event = next_callback_event
          break unless event

          deliver_callback(event)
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
          @callback_queue.shift
        end
      end

      def deliver_callback(event)
        channel = event.channel if event.kind == :market_data
        callback = @lock.synchronize do
          return unless active_callback_transport?(event.socket)

          @resolve_callback.call(channel, event.token, event.socket) if channel
        end
        channel ? callback&.call(event.message) : event.message.call
      rescue StandardError
        CallbackDispatcher.report_callback_failure
      end

      def active_callback_transport?(socket)
        !@stopped && socket && @callback_transport.equal?(socket) && !socket.closed?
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
