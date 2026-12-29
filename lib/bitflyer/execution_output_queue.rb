# frozen_string_literal: true

module Bitflyer
  class ExecutionOutputQueue
    def initialize(max_batches:, max_bytes:)
      @max_batches = max_batches
      @max_bytes = max_bytes
      @batches = []
      @pending_bytes = 0
      @lock = Mutex.new
      @ready = ConditionVariable.new
      @closed = false
    end

    def push(chunks)
      bytes = chunks.sum(&:bytesize)
      @lock.synchronize do
        return false if @closed || @batches.size >= @max_batches || @pending_bytes + bytes > @max_bytes

        @batches << [chunks, bytes]
        @pending_bytes += bytes
        @ready.signal
        true
      end
    end

    def pop
      @lock.synchronize do
        @ready.wait(@lock) while @batches.empty? && !@closed
        return if @batches.empty?

        chunks, bytes = @batches.shift
        @pending_bytes -= bytes
        chunks
      end
    end

    def close
      @lock.synchronize do
        @closed = true
        @ready.broadcast
      end
    end
  end
end
