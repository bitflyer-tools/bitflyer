# frozen_string_literal: true

module Bitflyer
  module Realtime
    class Transport
      class OutboundQueue
        attr_reader :overflow

        def initialize
          @lock = Mutex.new
          @ready = ConditionVariable.new
          @frames = []
          @bytes = 0
          @stopped = false
        end

        def publish(data, guard, completion)
          @lock.synchronize do
            raise IOError, 'WebSocket is closed' if @stopped || @overflow

            bytes = data.bytesize
            check_limit(bytes)
            @frames << [data, guard, completion]
            @bytes += bytes
            @ready.signal
            bytes
          end
        end

        def size
          @lock.synchronize { @frames.size }
        end

        def take
          @lock.synchronize do
            frame = @frames.shift
            @bytes -= frame.first.bytesize if frame
            frame
          end
        end

        def wait_for_work
          @lock.synchronize do
            @ready.wait(@lock) while @frames.empty? && !@close_event && !@stopped
            @frames.empty? ? @close_event : :frames
          end
        end

        def defer_close(event, payload)
          @lock.synchronize do
            return if @stopped

            @close_event = [event, payload]
            @ready.signal
          end
        end

        def closing?
          @lock.synchronize { !@close_event.nil? }
        end

        def stop
          @lock.synchronize do
            @stopped = true
            @frames.clear
            @bytes = 0
            @close_event = nil
            @ready.signal
          end
        end

        private

        def check_limit(bytes)
          return if @frames.size < MAX_OUTBOUND_FRAMES && @bytes + bytes <= MAX_OUTBOUND_BYTES

          error = IOError.new('WebSocket outbound queue limit exceeded')
          @overflow = error
          raise error
        end
      end
    end
  end
end
