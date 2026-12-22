# frozen_string_literal: true

module Bitflyer
  module Realtime
    def self.channel_setter_name(channel_name)
      "#{channel_name.gsub('lightning_', '').downcase}="
    end

    PUBLIC_EVENT_PREFIXES = {
      board_snapshot: 'lightning_board_snapshot',
      board: 'lightning_board',
      ticker: 'lightning_ticker',
      executions: 'lightning_executions'
    }.freeze
    private_constant :PUBLIC_EVENT_PREFIXES

    def self.public_channel_name(event, product_code)
      "#{PUBLIC_EVENT_PREFIXES.fetch(event)}_#{product_code}".freeze
    end

    markets = %w[BTC_JPY XRP_JPY ETH_JPY XLM_JPY MONA_JPY ETH_BTC BCH_BTC FX_BTC_JPY BTCJPY_MAT1WK BTCJPY_MAT2WK
                 BTCJPY_MAT3M].freeze
    public_channels = PUBLIC_EVENT_PREFIXES.keys.product(markets).map do |event, market|
      public_channel_name(event, market)
    end.freeze
    private_channels = %w[child_order_events parent_order_events].freeze

    PUBLIC_EVENT_NAMES = PUBLIC_EVENT_PREFIXES.values.freeze
    MARKETS = markets
    PUBLIC_CHANNEL_NAMES = public_channels
    PRIVATE_CHANNEL_NAMES = private_channels
    CHANNEL_NAMES = (public_channels + private_channels).freeze
  end
end
