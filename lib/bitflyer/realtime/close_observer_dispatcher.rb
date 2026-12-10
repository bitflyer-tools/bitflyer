# frozen_string_literal: true

module Bitflyer
  module Realtime
    class CloseObserverDispatcher
      def initialize
        @lock = Mutex.new
      end

      def dispatch(observer, reason)
        @lock.synchronize do
          if @worker&.alive?
            # Keep only the most recent pending close while an observer is running.
            @pending = [observer, reason]
          else
            @pending = nil
            @worker = Thread.new { drain([observer, reason]) }
          end
        end
      end

      private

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
      end

      def deliver(observer, reason)
        observer.call(reason)
      rescue StandardError
        nil
      end
    end
  end
end
