# frozen_string_literal: true

require_relative 'fifo_worker'

module Bitflyer
  module Realtime
    class ObserverDispatcher
      MAX_PENDING = 16

      def initialize
        @lock = Mutex.new
        @stopping = false
        @pending = []
        @worker = FifoWorker.new(@lock, @pending, stopping: -> { @stopping }) do |(_, observer, payload)|
          deliver(observer, payload)
        end
      end

      def dispatch(transport, observer, payload)
        @lock.synchronize do
          @worker.enqueue do
            return if @pending.size >= MAX_PENDING

            @stopping = false
            @pending << [transport, observer, payload]
          end
        end
      rescue ThreadError
        nil
      end

      def discard(transport)
        @lock.synchronize do
          @pending.delete_if { |owner, _, _| owner.equal?(transport) }
          return unless @pending.empty?

          @stopping = true
          @worker.wake
        end
      end

      private

      def deliver(observer, payload)
        observer.call(payload)
      rescue StandardError
        nil
      end
    end
  end
end
