# frozen_string_literal: true

require_relative 'channels'
require_relative 'order_book'

module Bitflyer
  module Realtime
    class OrderBookFeeds
      def initialize
        @books = {}
        @handles = {}
        @feeds = {}
      end

      def channels = @feeds.keys
      def include?(channel) = @feeds.key?(channel)
      def invalidate = @books.each_value(&:invalidate)

      def invalidate_feed(channel) = @feeds[channel]&.first&.invalidate

      def acknowledge_feed(channel)
        book, delta = @feeds[channel]
        book&.publish_snapshot if channel == delta
      end

      def register(product_code)
        delta, snapshot = product_channels(product_code)
        validate_channels(delta, snapshot) unless @books.key?(product_code)
        yield delta, snapshot
        book = @books[product_code] ||= register_order_book(delta, snapshot)
        @handles[product_code] ||= OrderBook::Handle.new(book)
      end

      def channels_for(product_code)
        product_channels(product_code) if @books.key?(product_code)
      end

      def release(product_code)
        book = @books.delete(product_code)
        return unless book

        @handles.delete(product_code)
        book.invalidate
        channels = product_channels(product_code)
        channels.each { |channel| @feeds.delete(channel) }
        channels
      end

      def route(channel, messages, &)
        feed = @feeds[channel]
        return unless feed

        book, delta_channel = feed
        state = feed_state(channel, delta_channel, &)
        return unless state
        return book.invalidate if messages.empty?

        messages.each do |message|
          if channel == delta_channel
            book.update(message)
          else
            book.replace(message, staged: state == :staged)
          end
        rescue StandardError
          next
        end
      end

      private

      def feed_state(channel, delta)
        state = yield(channel)
        return unless %i[started acknowledged].include?(state)

        delta_state = channel == delta ? state : yield(delta)
        return :ready if delta_state == :acknowledged

        :staged if delta_state == :started && (channel == delta || state == :acknowledged)
      end

      def product_channels(product_code)
        [Realtime.public_channel_name(:board, product_code).to_sym,
         Realtime.public_channel_name(:board_snapshot, product_code).to_sym]
      end

      def validate_channels(delta_channel, snapshot_channel)
        conflict = [delta_channel, snapshot_channel].find { |channel| include?(channel) }
        raise ArgumentError, "Order book channel already registered: #{conflict}" if conflict
      end

      def register_order_book(delta_channel, snapshot_channel)
        book = OrderBook.new
        @feeds[delta_channel] = [book, delta_channel]
        @feeds[snapshot_channel] = [book, delta_channel]
        book
      end
    end
  end
end
