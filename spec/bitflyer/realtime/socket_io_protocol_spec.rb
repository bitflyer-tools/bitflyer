# frozen_string_literal: true

require 'bigdecimal'
require 'spec_helper'

RSpec.describe Bitflyer::Realtime::SocketIOProtocol do
  describe '.parse_json' do
    it 'preserves decimal precision when validating escapes' do
      result = described_class.parse_json('["\u0061",0.1234567890123456789]', decimal_class: BigDecimal)
      expect(result).to eq(['a', BigDecimal('0.1234567890123456789')])
    end

    it 'rejects invalid escapes even when a decimal class is specified' do
      expect { described_class.parse_json('["\q",0.1]', decimal_class: BigDecimal) }.to raise_error(JSON::ParserError)
    end
  end

  describe '.acknowledge_subscription' do
    it 'ignores invalid strings returned by permissive JSON parsers' do
      subscriptions = instance_double(Bitflyer::Realtime::SubscriptionSession)
      allow(subscriptions).to receive(:acknowledge_subscription) do |&decode|
        expect(decode.call).to be_nil
      end
      invalid = "\xED\xB0\x80"
      json = '[{"errors":[{"\uDC00":1}]}]'
      allow(described_class).to receive(:parse_json).with(json).and_return([{ 'errors' => [{ invalid => 1 }] }])

      described_class.acknowledge_subscription(subscriptions, 1, json, nil)
      expect(subscriptions).to have_received(:acknowledge_subscription).with(1, nil)
    end
  end

  describe '.subscription_sequence' do
    it 'accepts the latest issued ID when its width increases' do
      expect(described_class.subscription_sequence('10', 9)).to be_nil
      expect(described_class.subscription_sequence('10', 10)).to eq(9)
      expect(described_class.subscription_sequence('11', 10)).to be_nil
      expect(described_class.subscription_sequence('9', 10)).to eq(8)
    end
  end

  describe '.decode_setup' do
    it 'defaults both missing heartbeat settings' do
      expect(described_class.decode_setup('{"sid":"session"}')).to eq(interval_ms: 25_000, timeout_ms: 60_000)
    end

    it 'truncates a fractional interval and defaults a missing timeout' do
      expect(described_class.decode_setup('{"pingInterval":1000.9}')).to eq(interval_ms: 1_000, timeout_ms: 60_000)
    end

    it 'truncates a fractional timeout and defaults a missing interval' do
      expect(described_class.decode_setup('{"pingTimeout":2000.9}')).to eq(interval_ms: 25_000, timeout_ms: 2_000)
    end

    it 'accepts the minimum interval and a zero timeout' do
      expect(described_class.decode_setup('{"pingInterval":1,"pingTimeout":0}')).to eq(interval_ms: 1, timeout_ms: 0)
    end

    it 'accepts both maximum heartbeat settings' do
      expect(described_class.decode_setup('{"pingInterval":120000,"pingTimeout":60000}'))
        .to eq(interval_ms: 120_000, timeout_ms: 60_000)
    end

    [
      '[]',
      '{"pingInterval":"1000"}',
      '{"pingInterval":0.9}',
      '{"pingInterval":1e999}',
      '{"pingInterval":120000.1}',
      '{"pingTimeout":null}',
      '{"pingTimeout":-0.1}',
      '{"pingTimeout":1e999}',
      '{"pingTimeout":60000.1}'
    ].each do |json|
      it "rejects #{json}" do
        expect(described_class.decode_setup(json)).to be_nil
      end
    end

    it 'raises a parse error for malformed JSON' do
      expect { described_class.decode_setup('{') }.to raise_error(JSON::ParserError)
    end
  end
end
