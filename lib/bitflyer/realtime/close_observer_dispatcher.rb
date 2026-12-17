# frozen_string_literal: true

require_relative 'latest_notification_worker'

module Bitflyer
  module Realtime
    class CloseObserverDispatcher
      def initialize
        @notifications = LatestNotificationWorker.new
      end

      def dispatch(observer, reason)
        @notifications.dispatch { deliver(observer, reason) }
      end

      private

      def deliver(observer, reason)
        observer.call(reason)
      rescue StandardError
        nil
      end
    end
  end
end
