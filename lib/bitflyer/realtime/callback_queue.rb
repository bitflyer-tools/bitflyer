# frozen_string_literal: true

module Bitflyer
  module Realtime
    # The dispatcher holds the lifecycle lock for mutations and final admission checks.
    class CallbackQueue
      CALLBACK_QUEUE_LIMIT = 1_024
      CALLBACK_PAYLOAD_LIMIT = 8 * 1024 * 1024
      FAILURE_NOTIFICATION_QUEUE_LIMIT = 1_024
      FAILURE_NOTIFICATION_PAYLOAD_LIMIT = 8 * 1024 * 1024
      private_constant :CALLBACK_QUEUE_LIMIT, :CALLBACK_PAYLOAD_LIMIT, :FAILURE_NOTIFICATION_QUEUE_LIMIT,
                       :FAILURE_NOTIFICATION_PAYLOAD_LIMIT

      Entry = Struct.new(:kind, :bytes, :channel, :token, :message, :socket, keyword_init: true)

      def initialize
        @entries = {}
        @entries.compare_by_identity
        @by_channel = {}
        @counts = Hash.new(0)
        @bytes = Hash.new(0)
      end

      def empty? = @entries.empty?

      def full?(kind)
        limit = kind == :market_data ? CALLBACK_QUEUE_LIMIT : FAILURE_NOTIFICATION_QUEUE_LIMIT
        @counts[kind] >= limit
      end

      def available_bytes(kind)
        limit = kind == :market_data ? CALLBACK_PAYLOAD_LIMIT : FAILURE_NOTIFICATION_PAYLOAD_LIMIT
        limit - @bytes[kind]
      end

      def fits?(kind, bytes)
        !full?(kind) && bytes <= available_bytes(kind)
      end

      def push(entry)
        @entries[entry] = true
        channel = entry.channel
        (@by_channel[channel] ||= []) << entry if channel
        @counts[entry.kind] += 1
        @bytes[entry.kind] += entry.bytes
      end

      def shift
        entry = @entries.shift&.first
        return unless entry

        unindex(entry.channel) if entry.channel
        release(entry)
        entry
      end

      def discard_channel(channel, keep_failures: false)
        pending = @by_channel[channel]
        return unless pending

        pending.delete_if do |entry|
          next false if keep_failures && entry.kind == :subscription_failed

          @entries.delete(entry)
          release(entry)
          true
        end
        @by_channel.delete(channel) if pending.empty?
      end

      def clear
        @entries.clear
        @by_channel.clear
        @counts.clear
        @bytes.clear
      end

      private

      def unindex(channel)
        pending = @by_channel.fetch(channel)
        pending.shift
        @by_channel.delete(channel) if pending.empty?
      end

      def release(entry)
        @counts[entry.kind] -= 1
        @bytes[entry.kind] -= entry.bytes
      end
    end
    private_constant :CallbackQueue
  end
end
