# frozen_string_literal: true

module Bitflyer
  module Realtime
    class CloseObserverDispatcher
      def initialize
        @lock = Mutex.new
      end

      def dispatch(observer, reason)
        @lock.synchronize do
          if @worker
            # Keep only the most recent pending close while an observer is running.
            @pending = [observer, reason]
          else
            start_worker([observer, reason])
          end
        end
      end

      private

      def start_worker(notification)
        @worker = Thread.new { drain(notification) }
        @pending = nil
      end

      def drain(notification)
        # @type var notification: notification?
        while notification
          deliver(*notification)
          notification = @lock.synchronize do
            pending = @pending
            @pending = nil
            @worker = nil unless pending
            pending
          end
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

      def deliver(observer, reason)
        observer.call(reason)
      rescue StandardError
        nil
      end
    end
  end
end
