# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::Heartbeat do
  describe '#setup' do
    it 'sets the effective heartbeat timings in milliseconds' do
      connection = instance_double(Bitflyer::Realtime::ConnectionLifecycle)
      heartbeat = described_class.new(connection, ->(_) {})

      heartbeat.setup(interval_ms: 1_000, timeout_ms: 0)

      expect(heartbeat.ping_interval).to eq(1_000)
      expect(heartbeat.ping_timeout).to eq(0)
    end
  end
end
