# frozen_string_literal: true

module Bitflyer
  module Realtime
    class ObserverDispatcher
      MAX_PENDING = 16

      def initialize
        @lock = Mutex.new
        @wakeup = ConditionVariable.new
        @stopping = false
        @pending = []
      end

      def dispatch(transport, observer, payload)
        @lock.synchronize do
          start_worker unless @worker
          return if @pending.size >= MAX_PENDING

          @stopping = false
          @pending << [transport, observer, payload]
          @wakeup.signal
        end
      rescue ThreadError
        nil
      end

      def discard(transport)
        @lock.synchronize do
          @pending.delete_if { |owner, _, _| owner.equal?(transport) }
          return unless @pending.empty?

          @stopping = true
          @wakeup.signal
        end
      end

      private

      def start_worker
        @worker = Thread.new { drain }
      end

      def drain
        loop do
          notification = next_notification
          break unless notification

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
          @wakeup.wait(@lock) while @pending.empty? && !@stopping
          @pending.shift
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
