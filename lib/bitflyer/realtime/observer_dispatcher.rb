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
          start_worker unless @worker
          return if @pending.size >= MAX_PENDING

          @pending << [transport, observer, payload]
        end
      rescue ThreadError
        nil
      end

      def discard(transport)
        @lock.synchronize { @pending.delete_if { |owner, _, _| owner.equal?(transport) } }
      end

      private

      def start_worker
        @worker = Thread.new { drain }
      end

      def drain
        while (notification = next_notification)
          _, observer, payload = notification
          deliver(observer, payload)
        end
      ensure
        @lock.synchronize do
          if @worker.equal?(Thread.current)
            @worker = nil
            start_worker unless @pending.empty?
          end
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
