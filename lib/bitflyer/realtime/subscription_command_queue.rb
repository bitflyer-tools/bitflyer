# frozen_string_literal: true

module Bitflyer
  module Realtime
    class SubscriptionCapacityError < RuntimeError; end

    class SubscriptionCommandQueue
      COMMAND_LIMIT = 1_024
      private_constant :COMMAND_LIMIT

      def initialize
        @commands = {}
      end

      def empty? = @commands.empty?

      def subscribe(channels, socket, pending_count:, before_enqueue: nil, &request_id)
        return if channels.empty?

        check_capacity(@commands.size, channels.size)
        check_capacity(pending_count, channels.size)
        before_enqueue&.call
        replay(channels, socket, &request_id)
      end

      # Setup replays all existing registrations, even above the runtime limit.
      def replay(channels, socket)
        channels.each do |channel|
          id = yield channel
          @commands[id] = [socket, [:subscribe, channel, id]]
        end
      end

      def cancel(ids, unsubscribes, socket)
        queued = ids.uniq.select { |id| @commands.key?(id) }
        check_capacity(@commands.size, unsubscribes.size - queued.size)
        yield if block_given? && !unsubscribes.empty?

        queued.each { |id| @commands.delete(id) }
        unsubscribes.each { |channel| @commands[Object.new] = [socket, [:unsubscribe, channel, nil]] }
      end

      def shift
        entry = @commands.shift
        return unless entry

        socket, command = entry.last
        [socket, command, command.last]
      end

      private

      def check_capacity(size, growth)
        return if growth <= 0 || size + growth <= COMMAND_LIMIT

        raise SubscriptionCapacityError, "Pending subscription command limit reached (#{COMMAND_LIMIT})"
      end
    end
  end
end
