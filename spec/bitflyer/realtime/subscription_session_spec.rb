# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::SubscriptionSession do
  describe '#private_channel?' do
    it 'avoids allocating a channel name on every check' do
      private_channel = described_class.allocate.method(:private_channel?)
      iterations = 10_000

      %i[lightning_ticker_BTC_JPY child_order_events parent_order_events].each do |channel|
        100.times { private_channel.call(channel) }
        before = GC.stat(:total_allocated_objects)
        iterations.times { private_channel.call(channel) }
        allocated = GC.stat(:total_allocated_objects) - before

        expect(allocated).to be < iterations
      end
    end
  end
end
