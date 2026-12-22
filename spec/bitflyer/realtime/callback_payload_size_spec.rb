# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime.const_get(:CallbackPayloadSize) do
  it 'matches compact JSON at integer and float formatting boundaries' do
    integers = [0, 9, 10, 99, 100, (2**63) - 1, 2**63, (2**63) + 1, (10**100) - 1, 10**100]
    floats = [-0.0, 0.1, 1e-10, 1e20, Float::MIN, Float::MAX, Float::NAN, Float::INFINITY, -Float::INFINITY]
    payload = [integers, integers.map(&:-@), floats]
    expected = JSON.generate(payload, allow_nan: true).bytesize

    expect(described_class.measure(payload, expected)).to eq(expected)
    expect(described_class.measure(payload, expected - 1)).to be_nil
  end

  it 'matches compact JSON for plain and escaped UTF-8 keys and values' do
    controls = (0..31).map(&:chr).join
    payload = { 'plain' => '日本語🙂', "é\"\\#{controls}" => "#{controls}\u2028\u2029/" }
    expected = JSON.generate(payload, allow_nan: true).bytesize

    expect(described_class.measure(payload, expected)).to eq(expected)
    expect(described_class.measure(payload, expected - 1)).to be_nil
  end

  it 'accounts for repeated mixed escapes without encoding the string' do
    payload = "🙂\x00\b\t\né\f\r\"\\\x1f" * 1_000
    expected = JSON.generate(payload).bytesize
    expect(JSON).not_to receive(:generate)

    expect(described_class.measure(payload, expected)).to eq(expected)
    expect(described_class.measure(payload, expected - 1)).to be_nil
    expect(described_class.measure(payload, payload.bytesize + 2) { expected }).to eq(expected)
  end
end
