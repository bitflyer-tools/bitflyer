# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'

describe Bitflyer::Realtime::Client do
  let(:client) { described_class.new('key', 'secret') }
  let(:websocket_client) { instance_double(Bitflyer::Realtime::WebSocketClient) }
  let(:callback) { ->(_message) {} }

  before do
    allow(Bitflyer::Realtime::WebSocketClient).to receive(:new).and_return(websocket_client)
  end

  it 'returns the callback from a direct public event setter call' do
    expect(websocket_client).to receive(:subscribe).with(channel_name: :lightning_ticker_BTC_JPY) do |&block|
      expect(block).to equal(callback)
      :transport_return
    end

    expect(client.public_send(:ticker_btc_jpy=, callback)).to equal(callback)
  end

  it 'returns the callback from a direct private event setter call' do
    expect(websocket_client).to receive(:subscribe).with(channel_name: :child_order_events) do |&block|
      expect(block).to equal(callback)
      nil
    end

    expect(client.public_send(:child_order_events=, callback)).to equal(callback)
  end

  it 'protects the channel used by a generated callback setter' do
    original_name = 'lightning_board_snapshot_BTC_JPY'
    channel_name = Bitflyer::Realtime::CHANNEL_NAMES.fetch(0)
    expect { channel_name.replace('unexpected') }.to raise_error(FrozenError)

    expect(websocket_client).to receive(:subscribe).with(channel_name: original_name.to_sym)
    client.board_snapshot_btc_jpy = callback
  ensure
    channel_name.replace(original_name) if channel_name && !channel_name.frozen?
  end

  it 'forwards subscription failure callbacks to the websocket client' do
    failure_callback = ->(_channel, _error) {}
    expect(websocket_client).to receive(:subscription_failed=).with(failure_callback)

    client.subscription_failed = failure_callback
  end

  it 'adds and removes ticker subscriptions in the README watchlist example' do
    readme = File.expand_path('../../../README.md', __dir__)
    example = File.read(readme).scan(/^```ruby\n(.*?)^```$/m).flatten.find do |snippet|
      snippet.include?('update_watchlist =')
    end
    expect(example).not_to be_nil

    expect(websocket_client).to receive(:subscribe).with(channel_name: :lightning_ticker_BTC_JPY).ordered
    expect(websocket_client).to receive(:subscribe).with(channel_name: :lightning_ticker_ETH_JPY).ordered
    expect($stdin).to receive(:gets).ordered.and_return("\n")
    expect(websocket_client).to receive(:unsubscribe).with(channel_name: :lightning_ticker_BTC_JPY).ordered
    expect(websocket_client).to receive(:subscribe).with(channel_name: :lightning_ticker_XRP_JPY).ordered
    expect($stdin).to receive(:gets).ordered.and_return("\n")
    expect(websocket_client).to receive(:shutdown).ordered

    expect { run_example(example) }.to output(/Press Enter to switch.*Press Enter to stop/m).to_stdout
  end

  it 'subscribes, unsubscribes, and shuts down in the realtime guide example' do
    guide = File.expand_path('../../../docs/realtime.md', __dir__)
    example = File.read(guide)[/^```ruby\n(.*?)^```$/m, 1]
    expect(example).not_to be_nil

    allow($stdin).to receive(:gets).and_return("\n")
    expect(websocket_client).to receive(:subscription_failed=).with(an_instance_of(Proc)).ordered
    expect(websocket_client).to receive(:subscribe).with(channel_name: :lightning_ticker_BTC_JPY).ordered
    expect(websocket_client).to receive(:unsubscribe).with(channel_name: :lightning_ticker_BTC_JPY).ordered
    expect(websocket_client).to receive(:shutdown).ordered

    expect { run_example(example) }.to output(/Press Enter/).to_stdout
  end

  describe 'channel mapping' do
    {
      board_snapshot_btc_jpy: :lightning_board_snapshot_BTC_JPY,
      board_eth_btc: :lightning_board_ETH_BTC,
      ticker_btcjpy_mat1wk: :lightning_ticker_BTCJPY_MAT1WK,
      executions_btc_jpy: :lightning_executions_BTC_JPY,
      executions_fx_btc_jpy: :lightning_executions_FX_BTC_JPY,
      child_order_events: :child_order_events,
      parent_order_events: :parent_order_events
    }.each do |setter, channel|
      it "subscribes #{setter}= to #{channel} with the assigned callback" do
        expect(websocket_client).to receive(:subscribe).with(channel_name: channel) do |&block|
          expect(block).to equal(callback)
        end

        described_class.new.public_send("#{setter}=", callback)
      end
    end
  end

  def run_example(source)
    Tempfile.create(['realtime_example', '.rb']) do |file|
      file.write(source)
      file.close
      load file.path, true
    end
  end
end
