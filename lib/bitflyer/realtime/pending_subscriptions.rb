# frozen_string_literal: true

module Bitflyer
  module Realtime
    class PendingSubscriptions
      ACK_TIMEOUT_MS = 10_000

      Request = Data.define(:id, :channel, :state)

      class Request
        def queued? = state == :queued
        def started? = state == :started
      end
      private_constant :ACK_TIMEOUT_MS, :Request

      attr_reader :next_sequence

      def initialize(&clock)
        @clock = clock
        @next_sequence = 0
        clear
      end

      def clear
        @by_id = {}
        @ids_by_channel = {}
        @runtime_deadlines = {}
        @setup_limit = 0
        @setup_count = 0
        @setup_deadline = nil
      end

      def size = @by_id.size
      def by_id(id) = @by_id[id]

      def by_channel(channel)
        id = @ids_by_channel[channel]
        @by_id.fetch(id) if id
      end

      def enqueue(channel)
        id = @next_sequence
        @next_sequence += 1
        @by_id[id] = Request.new(id, channel, :queued)
        @ids_by_channel[channel] = id
      end

      def mark_setup
        @setup_limit = @next_sequence
        @setup_count = size
        @setup_deadline = @clock.call + ACK_TIMEOUT_MS if setup_pending?
      end

      def setup?(id) = id < @setup_limit
      def setup_pending? = @setup_count.positive?

      def start_write?(id)
        request = by_id(id)
        return false unless request&.queued?

        @runtime_deadlines[request.channel] = @clock.call + ACK_TIMEOUT_MS unless setup?(id)
        @by_id[id] = request.with(state: :started)
        true
      end

      def remove(channel)
        id = @ids_by_channel.delete(channel)
        return unless id

        @by_id.delete(id)
        @runtime_deadlines.delete(channel)
        @setup_count -= 1 if setup?(id)
      end

      def expire_setup
        deadline = @setup_deadline
        return unless deadline && setup_pending? && @clock.call >= deadline

        clear
        true
      end

      def expire_runtime_request(channel, now = @clock.call)
        deadline = @runtime_deadlines[channel]
        return unless deadline && now >= deadline

        remove(channel)
        true
      end

      def expire_runtime
        now = @clock.call
        # A fixed timeout on a monotonic clock keeps deadlines in insertion order.
        @runtime_deadlines.each_key.take_while { |channel| expire_runtime_request(channel, now) }
      end
    end
  end
end
