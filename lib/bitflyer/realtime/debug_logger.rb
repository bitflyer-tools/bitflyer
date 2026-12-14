# frozen_string_literal: true

module Bitflyer
  module Realtime
    class DebugLogger
      MAX_PENDING = 64
      private_constant :MAX_PENDING

      def initialize
        @pending = SizedQueue.new(MAX_PENDING)
        @worker = Thread.new { drain }
      end

      def enqueue(message)
        @pending.push([message], true)
        nil
      rescue ThreadError, ClosedQueueError
        nil
      end

      def stop
        @pending.close
        @pending.clear
        @worker.kill unless Thread.current == @worker
      end

      private

      def drain
        while (entry = @pending.pop)
          write(entry.first)
        end
      end

      def write(message)
        p message
      rescue StandardError
        nil
      end
    end
  end
end
