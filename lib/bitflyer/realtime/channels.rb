# frozen_string_literal: true

module Bitflyer
  module Realtime
    def self.channel_setter_name(channel_name)
      "#{channel_name.gsub('lightning_', '').downcase}="
    end

    public_events = %w[lightning_board_snapshot lightning_board lightning_ticker lightning_executions].freeze
    markets = %w[BTC_JPY XRP_JPY ETH_JPY XLM_JPY MONA_JPY ETH_BTC BCH_BTC FX_BTC_JPY BTCJPY_MAT1WK BTCJPY_MAT2WK
                 BTCJPY_MAT3M].freeze
    public_channels = public_events.product(markets).map { |event, market| "#{event}_#{market}".freeze }.freeze
    private_channels = %w[child_order_events parent_order_events].freeze

    PUBLIC_EVENT_NAMES = public_events
    MARKETS = markets
    PUBLIC_CHANNEL_NAMES = public_channels
    PRIVATE_CHANNEL_NAMES = private_channels
    CHANNEL_NAMES = (public_channels + private_channels).freeze
  end
end
