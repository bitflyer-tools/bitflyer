# frozen_string_literal: true

require_relative 'callback_payload_size'
require_relative 'callback_queue'
require_relative 'fifo_worker'
require_relative 'latest_notification_worker'

module Bitflyer
  module Realtime
    class CallbackDispatcher
      DIAGNOSTIC_LOCK = Mutex.new
      DIAGNOSTIC_READY = ConditionVariable.new
      private_constant :DIAGNOSTIC_LOCK, :DIAGNOSTIC_READY

      attr_reader :disconnected

      def self.report_callback_failure
        DIAGNOSTIC_LOCK.synchronize do
          return if @diagnostic_output && @diagnostic_worker&.alive?

          @diagnostic_worker = Thread.new { loop { write_diagnostic } } unless @diagnostic_worker&.alive?
          @diagnostic_output = $stdout
          DIAGNOSTIC_READY.signal
        end
      rescue ThreadError
        nil
      end

      def self.write_diagnostic
        output = DIAGNOSTIC_LOCK.synchronize do
          DIAGNOSTIC_READY.wait(DIAGNOSTIC_LOCK) until @diagnostic_output
          @diagnostic_output
        end
        output&.puts 'Realtime callback failed'
      rescue StandardError
        nil
      ensure
        DIAGNOSTIC_LOCK.synchronize { @diagnostic_output = nil }
      end
      private_class_method :write_diagnostic

      def initialize(lock, &resolve_callback)
        @lock = lock
        @resolve_callback = resolve_callback
        @disconnect_notifications = LatestNotificationWorker.new
        @callback_queue = CallbackQueue.new
        @callback_worker = FifoWorker.new(lock, @callback_queue, stopping: -> { @stopped }) do |event|
          invoke_callback { deliver_callback(event) }
        end
        @callback_overflow = false
        @callback_startup_failure = false
      end

      # Session transitions and channel cancellation call these with the lifecycle lock held.
      def reset(socket = nil)
        @callback_transport = socket
        @callback_queue.clear
      end

      def stop
        @stopped = true
        reset
        @callback_worker.wake
      end

      def take_callback_overflow
        @lock.synchronize do
          overflow = @callback_overflow
          @callback_overflow = false
          overflow
        end
      end

      def take_callback_startup_failure
        @lock.synchronize do
          failed = @callback_startup_failure
          @callback_startup_failure = false
          failed
        end
      end

      def enqueue_callback(channel, token, message, socket)
        bytes = payload_size(:market_data, message)
        @lock.synchronize do
          return unless active_callback_transport?(socket)
          return unless @resolve_callback.call(channel, token, socket)
          return @callback_overflow = true unless bytes && @callback_queue.fits?(:market_data, bytes)

          entry = CallbackQueue::Entry.new(kind: :market_data, bytes:, channel:, token:, message:, socket:)
          @callback_startup_failure = true if push_callback(entry) == :startup_failed
        end
      end

      def invoke_callback
        yield
      rescue StandardError
        CallbackDispatcher.report_callback_failure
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
        @callback_worker.enqueue { @callback_queue.push(entry) }
      end

      def deliver_callback(event)
        channel = event.channel if event.kind == :market_data
        callback = @lock.synchronize do
          return unless active_callback_transport?(event.socket)

          @resolve_callback.call(channel, event.token, event.socket) if channel
        end
        channel ? callback&.call(event.message) : event.message.call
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
