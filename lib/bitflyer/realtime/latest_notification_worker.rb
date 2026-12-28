# frozen_string_literal: true

module Bitflyer
  module Realtime
    class LatestNotificationWorker
      def initialize
        @lock = Mutex.new
      end

      def dispatch(&notification)
        @lock.synchronize do
          if @worker
            @pending = notification
          else
            start_worker(notification)
          end
        end
      end

      private

      def start_worker(notification)
        @pending = nil
        @worker = Thread.new { drain(notification) }
      rescue ThreadError
        nil
      end

      def drain(notification)
        # @type var notification: notification?
        while notification
          notification.call
          notification = next_notification
        end
      ensure
        @lock.synchronize do
          if @worker.equal?(Thread.current)
            @worker = nil
            pending = @pending
            start_worker(pending) if pending
          end
        end
      end

      def next_notification
        @lock.synchronize do
          pending = @pending
          @pending = nil
          @worker = nil unless pending
          pending
        end
      end
    end
  end
end
