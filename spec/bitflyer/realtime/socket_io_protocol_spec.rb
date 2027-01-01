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

  describe '.event_channel_hint' do
    it 'recognizes an unescaped channel without parsing the payload' do
      expect(described_class.event_channel_hint(' [ "ticker",')).to eq('ticker')
    end

    it 'leaves escaped channel names to the JSON decoder' do
      json = '["tick\u0065r",0.1234567890123456789]'
      expect(described_class.event_channel_hint(json)).to be_nil
      expect(described_class.parse_json(json, decimal_class: BigDecimal))
        .to eql(['ticker', BigDecimal('0.1234567890123456789')])
    end
  end

  describe '.decode_subscription_acknowledgment' do
    it 'distinguishes success from a non-array acknowledgment' do
      expect(described_class.decode_subscription_acknowledgment('[null]')).to eq([nil])
      expect(described_class.decode_subscription_acknowledgment('[]')).to eq([nil])
      expect(described_class.decode_subscription_acknowledgment('null')).to be_nil
    end

    it 'returns only the first argument as the subscription error' do
      expect(described_class.decode_subscription_acknowledgment('["rejected",1]')).to eq(['rejected'])
    end
  end

  describe '.subscription_sequence' do
    it 'rejects an oversized ID before converting it to an integer' do
      id = '9' * 10_000
      expect(id).not_to receive(:to_i)
      expect(described_class.subscription_sequence(id, 10)).to be_nil
    end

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
