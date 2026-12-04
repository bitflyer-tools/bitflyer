# frozen_string_literal: true

require 'bitflyer'

describe Bitflyer::MarketData do
  def execution(id, timestamp, price, size)
    { 'id' => id, 'exec_date' => timestamp, 'price' => price, 'size' => size }
  end

  it 'builds the same chronological candles from newest-first and oldest-first executions' do
    executions = [
      execution(8, '2026-12-03T00:03:00Z', 108, 0.5),
      execution(5, '2026-12-03T00:01:00Z', 102, 0.4),
      execution(4, '2026-12-03T00:00:59.9999999Z', 101, 0.7),
      execution(3, '2026-12-03T00:00:48Z', 97, 0.2),
      execution(2, '2026-12-03T00:00:25Z', 110, 0.4),
      execution(1, '2026-12-03T00:00:00Z', 100, 0.1)
    ]
    expected = [
      { start: Time.utc(2026, 12, 3), open: 100, high: 110, low: 97, close: 101, volume: 1.4 },
      { start: Time.utc(2026, 12, 3, 0, 1), open: 102, high: 102, low: 102, close: 102, volume: 0.4 },
      { start: Time.utc(2026, 12, 3, 0, 3), open: 108, high: 108, low: 108, close: 108, volume: 0.5 }
    ]

    expect(described_class.ohlcv(executions.each, interval: 60)).to eq(expected)
    expect(described_class.ohlcv(executions.reverse_each, interval: 60)).to eq(expected)
  end

  it 'uses the execution ID to order trades at the same instant' do
    executions = [
      execution(3, '2026-12-03T00:00:00.1234567', 102, 0.1),
      execution(1, '2026-12-03T09:00:00.1234567+09:00', 101, 0.2),
      execution(2, '2026-12-03T00:00:00.1234567Z', 103, 0.3)
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq([
      { start: Time.utc(2026, 12, 3), open: 101, high: 103, low: 101, close: 102, volume: 0.6 }
    ])
  end

  it 'returns no candles for an empty enumerable' do
    expect(described_class.ohlcv([], interval: 60)).to eq([])
  end

  it 'rejects intervals that are not positive integers' do
    [0, -60, 0.5, '60', nil].each do |interval|
      expect { described_class.ohlcv([], interval: interval) }.to raise_error(ArgumentError, /positive integer/)
    end
  end
end
