# frozen_string_literal: true

require 'bitflyer'
require 'json'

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

    expected = [
      { start: Time.utc(2026, 12, 3), open: 101, high: 103, low: 101, close: 102, volume: 0.6 }
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq(expected)
  end

  it 'orders equal timestamps by numeric ID in either input order' do
    executions = [
      execution(10, '2025-01-01T00:00:00Z', 100, 1),
      execution(2, '2025-01-01T00:00:00Z', 200, 1)
    ]
    expected = [
      { start: Time.utc(2025, 1, 1), open: 200, high: 200, low: 100, close: 100, volume: 2.0 }
    ]

    [executions, executions.reverse].each do |records|
      expect(described_class.ohlcv(records, interval: 60)).to eq(expected)
    end
  end

  it 'orders by timestamp before ID and counts duplicate keys in any traversal order' do
    early = '2026-12-03T00:00:01Z'
    late = '2026-12-03T00:00:02Z'
    records = [
      execution(8, early, 100, 0.1),
      execution(9, early, 110, 0.2),
      execution(9, early, 110, 0.2),
      execution(1, late, 90, 0.3),
      execution(2, late, 105, 0.4)
    ]
    expected = [{ start: Time.utc(2026, 12, 3), open: 100, high: 110, low: 90, close: 105, volume: 1.2 }]

    [records, records.reverse, records.values_at(3, 1, 4, 0, 2)].each do |input|
      expect(described_class.ohlcv(input, interval: 60)).to eq(expected)
    end
  end

  it 'keeps the first price seen for duplicate opening and closing keys' do
    timestamp = '2026-12-03T00:00:00Z'
    records = [
      execution(1, timestamp, 100, 0.1),
      execution(2, timestamp, 105, 0.2),
      execution(1, timestamp, 90, 0.3),
      execution(2, timestamp, 110, 0.4)
    ]

    expect(described_class.ohlcv(records, interval: 60)).to eq(
      [{ start: Time.utc(2026, 12, 3), open: 100, high: 110, low: 90, close: 105, volume: 1.0 }]
    )
  end

  it 'parses each consecutive run of equal timestamp strings once per traversal' do
    first = '2026-12-03T00:00:00Z'
    second = '2026-12-03T00:01:00.123Z'
    records = [first, first.dup, second, second.dup, first].map.with_index { |date, id| execution(id, date, 100, 1) }

    expect(Time).not_to receive(:iso8601)
    expect(described_class).to receive(:execution_time).with(first).exactly(4).times.and_call_original
    expect(described_class).to receive(:execution_time).with(second).twice.and_call_original

    2.times { described_class.ohlcv(records, interval: 60) }
  end

  it 'tracks changes to a timestamp buffer reused by an enumerator' do
    records = Enumerator.new do |yielder|
      date = +'2026-12-03T00:00:00Z'
      yielder << execution(1, date, 100, 1)
      yielder << execution(2, date.replace('2026-12-03T00:01:00Z'), 101, 1)
    end

    expected = [Time.utc(2026, 12, 3), Time.utc(2026, 12, 3, 0, 1)]

    expect(described_class.ohlcv(records, interval: 60).map { |candle| candle.fetch(:start) }).to eq(expected)
  end

  it 'validates a reused timestamp buffer after its contents become invalid' do
    records = Enumerator.new do |yielder|
      date = +'2026-02-28T00:00:00Z'
      yielder << execution(1, date, 100, 1)
      yielder << execution(2, date.replace('2026-02-29T00:00:00Z'), 101, 1)
    end

    expect { described_class.ohlcv(records, interval: 60) }.to raise_error(ArgumentError, /valid calendar date/)
  end

  it 'rejects non-integer IDs even for a single execution' do
    ['2', nil, true, false, 2.5, 2.0].each do |id|
      record = execution(id, '2025-01-01T00:00:00Z', 100, 1)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution ID/)
    end
  end

  it 'orders fractional executions within a second and preserves the next candle boundary' do
    executions = [
      execution(3, ' 2026-12-03T09:00:59.999999998+09 ', 100, 1),
      execution(1, '2026-12-03T09:00:59.999999999+0900', 101, 1),
      execution(2, '2026-12-03T00:01:00Z', 102, 1)
    ]

    expected = [
      { start: Time.utc(2026, 12, 3), open: 100, high: 101, low: 100, close: 101, volume: 2.0 },
      { start: Time.utc(2026, 12, 3, 0, 1), open: 102, high: 102, low: 102, close: 102, volume: 1.0 }
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq(expected)
  end

  it 'orders UTC milliseconds between adjacent nanoseconds across time zones' do
    records = [
      execution(2, '2024-02-29T23:59:59.007Z', 102, 1),
      execution(1, '2024-02-29T23:59:59.007000001Z', 103, 1),
      execution(3, '2024-03-01T08:59:59.006999999+09:00', 101, 1)
    ]
    expected = [{ start: Time.utc(2024, 2, 29, 23, 59), open: 101, high: 103, low: 101, close: 103, volume: 3.0 }]

    expect(described_class.ohlcv(records, interval: 60)).to eq(expected)
    expect(described_class.ohlcv(records.reverse_each, interval: 60)).to eq(expected)
  end

  %w[
    12:34:56Z 2026/01/01T12:34:56Z 2026-01T12:34:56Z
    2026-02-29T00:00:00Z 1900-02-29T00:00:00.123Z 2026-04-31T00:00:00+09:00
  ].each do |timestamp|
    it "reports an invalid calendar date for #{timestamp}" do
      record = execution(1, timestamp, 100, 1)
      expect { described_class.ohlcv([record], interval: 60) }
        .to raise_error(ArgumentError, 'execution timestamp must contain a valid calendar date')
    end
  end

  %w[
    2026-01-01T12:34:60Z 2026-01-01T12:60:00.000Z 2026-01-01T24:00:00.001Z
    2026-01-01T24:00:00.5Z 2026-01-01T24:00:00.000000001+09:00
  ].each do |timestamp|
    it "rejects the impossible clock time in #{timestamp} before parsing the timestamp" do
      record = execution(1, timestamp, 100, 1)
      expect(Time).not_to receive(:iso8601)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /clock time/)
    end
  end

  it 'separates executions across UTC midnight and accepts hour 24 only at exact midnight' do
    executions = [
      execution(1, '2026-01-01T23:59:59.999999999Z', 100, 1),
      execution(2, '2026-01-01T24:00:00.000Z', 101, 1),
      execution(3, '2026-01-02T09:00:00.000000001+09:00', 102, 1)
    ]
    expected = [
      { start: Time.utc(2026, 1, 1, 23, 59), open: 100, high: 100, low: 100, close: 100, volume: 1.0 },
      { start: Time.utc(2026, 1, 2), open: 101, high: 102, low: 101, close: 102, volume: 2.0 }
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq(expected)
  end

  %w[+01:75 -00:60 +0960].each do |offset|
    it "rejects invalid offset minutes in #{offset} before parsing the timestamp" do
      record = execution(1, "2026-01-01T01:10:00#{offset}", 100, 1)
      expect(Time).not_to receive(:iso8601)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /offset/)
    end
  end

  it 'buckets equivalent numeric offsets on the previous UTC date' do
    executions = [
      execution(1, '2026-01-01T00:59:00+01:59', 100, 1),
      execution(2, '2026-01-01T00:59:00+0159', 101, 1),
      execution(3, '2026-01-01T00:00:00+01', 102, 1)
    ]

    expected = [
      { start: Time.utc(2025, 12, 31, 23), open: 100, high: 102, low: 100, close: 102, volume: 3.0 }
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq(expected)
  end

  it 'buckets a valid leap day execution on the previous UTC date' do
    record = execution(1, '2024-02-29T00:00:00.123456789+09:00', 100, 1)

    expect(described_class.ohlcv([record], interval: 60).first.fetch(:start)).to eq(Time.utc(2024, 2, 28, 15))
  end

  it 'rejects overlong or overly precise JSON timestamps before converting them to Time' do
    timestamps = ['2026-12-03T00:00:00.1234567890Z', "#{' ' * 65}2026-12-03T00:00:00Z"]
    expect(Time).not_to receive(:iso8601)

    timestamps.each do |timestamp|
      record = JSON.parse(JSON.generate(execution(1, timestamp, 100, 1)))
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution timestamp/)
    end
  end

  it 'returns no candles for an empty enumerable' do
    expect(described_class.ohlcv([], interval: 60)).to eq([])
  end

  it 'compares execution prices numerically within a bucket' do
    executions = [
      execution(1, '2026-12-03T00:00:00Z', 9, 1),
      execution(2, '2026-12-03T00:00:01Z', 10, 1),
      execution(3, '2026-12-03T00:00:02Z', 9.5, 1)
    ]

    expected = [
      { start: Time.utc(2026, 12, 3), open: 9, high: 10, low: 9, close: 9.5, volume: 3.0 }
    ]

    expect(described_class.ohlcv(executions, interval: 60)).to eq(expected)
  end

  it 'rejects unsupported prices even for a single execution' do
    ['9', nil, true, Rational(9), Float::NAN, Float::INFINITY, -Float::INFINITY].each do |price|
      record = execution(1, '2026-12-03T00:00:00Z', price, 1)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution price/)
    end
  end

  it 'sums integer sizes without converting them to Rational' do
    expect(described_class).not_to receive(:Rational)
    executions = [2**53, 1, 1, -(2**53)].each_with_index.map do |size, id|
      execution(id, '2026-12-03T00:00:00Z', 100, size)
    end

    expect(described_class.ohlcv(executions, interval: 60).first.fetch(:volume)).to eql(2.0)
  end

  it 'adds integer, float, and decimal string sizes exactly before converting the volume to a float' do
    sizes = [(2**53) + 1, 0.1, '0.20', -(2**53), '3e-1']
    executions = sizes.each_with_index.map { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class.ohlcv(executions, interval: 60).first.fetch(:volume)).to eq(1.6)
  end

  it 'preserves a single fractional size supplied as a float or decimal string' do
    [9.831534453572127, '9.831534453572127'].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect(described_class.ohlcv([record], interval: 60).first.fetch(:volume)).to eql(9.831534453572127)
    end
  end

  it 'rounds the exact sum of fractional sizes to the nearest float' do
    sizes = [9.8, '0.031534453572127']
    records = sizes.each_with_index.map { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eql(9.831534453572127)
  end

  it 'rounds halfway totals to the even significand' do
    { 0.5 => 0, 1.5 => 2 }.each do |size, offset|
      records = [2**52, size].each_with_index.map { |value, id| execution(id, '2026-12-03T00:00:00Z', 100, value) }
      expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eql(((2**52) + offset).to_f)
    end
  end

  it 'accepts a decimal point without fractional digits with or without an exponent' do
    volumes = %w[1.e1 1.0e1 10.].map do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      described_class.ohlcv([record], interval: 60).first.fetch(:volume)
    end

    expect(volumes).to eq([10.0, 10.0, 10.0])
  end

  it 'sums float sizes through their decimal representations' do
    sizes = [0.1, 0.2, -0.3]
    executions = sizes.each_with_index.map { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class.ohlcv(executions, interval: 60).first.fetch(:volume)).to eq(0.0)
  end

  it 'sums changing fractional runs exactly across representations and integer sizes' do
    sizes = [2**53, 0.1, '0.10', 0.2, 0.2, -(2**53), '-0.3', -0.3]
    records = sizes.map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.0)
  end

  it 'counts repeated sizes independently in interleaved buckets' do
    records = [
      execution(1, '2026-12-03T00:00:00Z', 100, 0.1),
      execution(2, '2026-12-03T00:01:00Z', 100, 0.2),
      execution(3, '2026-12-03T00:00:00Z', 100, 0.1),
      execution(4, '2026-12-03T00:01:00Z', 100, '0.20'),
      execution(5, '2026-12-03T00:00:00Z', 100, 0.1),
      execution(6, '2026-12-03T00:00:00Z', 100, 0.2),
      execution(7, '2026-12-03T00:01:00Z', 100, 0.2)
    ]

    expect(described_class.ohlcv(records, interval: 60).map { |candle| candle.fetch(:volume) }).to eq([0.5, 0.6])
  end

  it 'allows overflowing fractional runs to cancel before final conversion' do
    sizes = [1e308, 1e308, -1e308, -1e308, 0.1, 0.1]
    records = sizes.map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.2)
  end

  it 'reuses consecutive and alternating float sizes within each traversal' do
    sizes = [0.1, 0.1, 0.2, 0.2, 0.1, 0.2, '-0.9']
    records = sizes.map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class).to receive(:float_size).with(0.1).twice.and_call_original
    expect(described_class).to receive(:float_size).with(0.2).twice.and_call_original

    2.times { expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.0) }
  end

  it 'converts alternating decimal strings once per distinct size per traversal' do
    sizes = %w[0.1 0.2 0.1 0.2 0.1 0.2].map(&:dup)
    records = sizes.map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class).to receive(:validated_size_decimal).with('0.1').twice.and_call_original
    expect(described_class).to receive(:validated_size_decimal).with('0.2').twice.and_call_original

    2.times { expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.9) }
  end

  it 'evicts the oldest conversion when a third distinct size arrives' do
    sizes = %w[0.1 0.2 0.3 0.1]
    records = sizes.map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }

    expect(described_class).to receive(:execution_size).with('0.1').twice.and_call_original
    expect(described_class).to receive(:execution_size).with('0.2').once.and_call_original
    expect(described_class).to receive(:execution_size).with('0.3').once.and_call_original

    expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.7)
  end

  it 'tracks changes to a size buffer reused by an enumerator' do
    buffer = Class.new(String).new
    records = %w[0.1 0.1 0.2 0.1].lazy.with_index.map do |size, id|
      execution(id, '2026-12-03T00:00:00Z', 100, buffer.replace(size))
    end

    expect(described_class).to receive(:execution_size).twice.and_call_original
    expect(described_class.ohlcv(records, interval: 60).first.fetch(:volume)).to eq(0.5)
  end

  it 'validates a reused size buffer after its contents become invalid' do
    buffer = +''
    records = %w[0.1 0.2 0.1 invalid].lazy.with_index.map do |size, id|
      execution(id, '2026-12-03T00:00:00Z', 100, buffer.replace(size))
    end

    expect { described_class.ohlcv(records, interval: 60) }.to raise_error(ArgumentError, /execution size/)
  end

  it 'validates changed sizes after repeated floats' do
    [Float::NAN, Float::INFINITY, -Float::INFINITY, Rational(1)].each do |invalid|
      records = [1.0, 1.0, invalid].map.with_index { |size, id| execution(id, '2026-12-03T00:00:00Z', 100, size) }
      expect { described_class.ohlcv(records, interval: 60) }.to raise_error(ArgumentError, /execution size/)
    end
  end

  it 'accepts finite float extremes without validating them as strings' do
    expect(described_class).not_to receive(:validated_size_decimal)

    [Float::MAX, -Float::MAX, Float::MIN, 0.0.next_float].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect(described_class.ohlcv([record], interval: 60).first.fetch(:volume)).to eq(size)
    end
  end

  it 'rejects out-of-range JSON sizes before converting any of them to Rational' do
    sizes = ['0e1000000', '1e-1000000', '2e308', '2.e308', "0.#{'1' * 309}", '1' * 321, 10**309]
    expect(described_class).not_to receive(:Rational)

    sizes.each do |size|
      record = JSON.parse(JSON.generate(execution(1, '2026-12-03T00:00:00Z', 100, size)))
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution size/)
    end
  end

  it 'accepts integer sizes through the finite float boundary without validating them as strings' do
    expect(described_class).not_to receive(:validated_size_decimal)
    max_finite_size = (1 << Float::MAX_EXP) - (1 << (Float::MAX_EXP - Float::MANT_DIG - 1)) - 1

    [0, 1, -1, Float::MAX.to_i, max_finite_size, -max_finite_size].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect(described_class.ohlcv([record], interval: 60).first.fetch(:volume)).to eq(size.to_f)
    end
  end

  it 'rejects integers at the float overflow threshold before converting them to Rational' do
    expect(described_class).not_to receive(:Rational)
    overflow_size = (1 << Float::MAX_EXP) - (1 << (Float::MAX_EXP - Float::MANT_DIG - 1))

    [overflow_size, -overflow_size].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution size/)
    end
  end

  it 'rejects nondecimal and nonfinite sizes' do
    [nil, true, [], {}, '1/2', Float::NAN, Float::INFINITY, -Float::INFINITY].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect { described_class.ohlcv([record], interval: 60) }.to raise_error(ArgumentError, /execution size/)
    end
  end

  it 'raises when individually finite sizes sum to a nonfinite candle volume' do
    [Float::MAX.to_i, 1e308, '1e308'].each do |size|
      record = execution(1, '2026-12-03T00:00:00Z', 100, size)
      expect(described_class.ohlcv([record], interval: 60).first.fetch(:volume)).to eq(size.to_f)
      expect { described_class.ohlcv([record, record], interval: 60) }.to raise_error(ArgumentError, /candle volume/)
    end
  end

  it 'rejects intervals that are not positive integers' do
    [0, -60, 0.5, '60', nil].each do |interval|
      expect { described_class.ohlcv([], interval: interval) }.to raise_error(ArgumentError, /positive integer/)
    end
  end
end
