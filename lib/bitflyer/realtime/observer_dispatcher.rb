# frozen_string_literal: true

module Bitflyer
  module Realtime
    class ObserverDispatcher
      MAX_PENDING = 16

      def initialize
        @lock = Mutex.new
        @pending = []
      end

      def dispatch(transport, observer, payload)
        @lock.synchronize do
          return if @pending.size >= MAX_PENDING

          @worker = Thread.new { drain } unless @worker&.alive?
          @pending << [transport, observer, payload]
        end
      rescue ThreadError
        nil
      end

      def discard(transport)
        @lock.synchronize { @pending.delete_if { |owner, _, _| owner.equal?(transport) } }
      end

      private

      def drain
        while (notification = next_notification)
          _, observer, payload = notification
          deliver(observer, payload)
        end
      end

      def next_notification
        @lock.synchronize do
          notification = @pending.shift
          @worker = nil unless notification
          notification
        end
      end

      def deliver(observer, payload)
        observer.call(payload)
      rescue StandardError
        nil
      end
    end
  end
end
