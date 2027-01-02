# frozen_string_literal: true

module Bitflyer
  module Realtime
    class FifoWorker
      def initialize(lock, queue, stopping:, &deliver)
        @lock = lock
        @queue = queue
        @stopping = stopping
        @deliver = deliver
        @wakeup = ConditionVariable.new
      end

      # Both operations run under the dispatcher's lock.
      def enqueue
        return :startup_failed unless @thread&.alive? || start

        yield
        wake
        :enqueued
      end

      def wake
        @wakeup.signal
      end

      private

      def start
        @thread = Thread.new { drain }
      rescue ThreadError
        nil
      end

      def drain
        loop do
          entry = next_entry
          break unless entry

          @deliver.call(entry)
        end
      ensure
        @lock.synchronize do
          if @thread.equal?(Thread.current)
            @thread = nil
            start unless @queue.empty? || @stopping.call
          end
        end
      end

      def next_entry
        @lock.synchronize do
          @wakeup.wait(@lock) while @queue.empty? && !@stopping.call
          @queue.shift
        end
      end
    end
    private_constant :FifoWorker
  end
end
