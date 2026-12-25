# frozen_string_literal: true

require 'spec_helper'
require 'zlib'

describe Bitflyer::HTTP.const_get(:ContentDecoder) do
  let(:first) { Zlib.gzip('first') }
  let(:second) { Zlib.gzip('second') }
  let(:deflated) { Zlib.deflate('payload') }

  it 'decodes concatenated gzip members including empty members' do
    expect(decode('gzip', [first + Zlib.gzip('') + second])).to eq('firstsecond')
  end

  it 'decodes gzip members split across single-byte chunks' do
    expect(decode('x-gzip', (first + second).bytes.map(&:chr))).to eq('firstsecond')
  end

  it 'yields decoded data before reading the next member' do
    output = +''
    chunks = Enumerator.new do |input|
      input << first
      expect(output).to eq('first')
      input << second
    end

    described_class.decode_chunks('gzip', chunks) { |chunk| output << chunk }
    expect(output).to eq('firstsecond')
  end

  %w[gzip x-gzip].each do |encoding|
    it "rejects zlib-wrapped input declared as #{encoding}" do
      expect { decode(encoding, [deflated]) }.to raise_error(Zlib::DataError)
    end

    it "rejects a zlib stream after a valid #{encoding} member" do
      expect { decode(encoding, [first + deflated]) }.to raise_error(Zlib::DataError)
    end
  end

  it 'rejects a truncated final gzip member' do
    expect { decode('gzip', [first + second.byteslice(0...-1)]) }.to raise_error(Zlib::BufError)
  end

  it 'decodes deflate input split across single-byte chunks' do
    expect(decode('deflate', deflated.bytes.map(&:chr))).to eq('payload')
  end

  it 'rejects gzip input declared as deflate' do
    expect { decode('deflate', [first]) }.to raise_error(Zlib::DataError)
  end

  it 'rejects a truncated deflate stream' do
    expect { decode('deflate', [deflated.byteslice(0...-1)]) }.to raise_error(Zlib::BufError)
  end

  it 'rejects trailing deflate bytes in the same chunk' do
    expect { decode('deflate', ["#{deflated}extra"]) }
      .to raise_error(Zlib::DataError, 'Trailing bytes after deflate stream')
  end

  it 'rejects trailing deflate bytes in a later chunk' do
    expect { decode('deflate', [deflated, 'extra']) }
      .to raise_error(Zlib::DataError, 'Trailing bytes after deflate stream')
  end

  def decode(encoding, chunks)
    output = +''
    described_class.decode_chunks(encoding, chunks.each) { |chunk| output << chunk }
    output
  end
end
