# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer.const_get(:JsonParser) do
  describe '.parse' do
    before do
      allow(JSON).to receive(:parse).and_wrap_original do |parse, source, **options|
        parse.call(source, allow_comments: true, **options)
      end
    end

    it 'skips recursive validation for unescaped ASCII JSON' do
      expect(described_class).not_to receive(:valid_unicode?)

      expect(described_class.parse('[{"side":"BUY","size":0.11}]')).to eq([{ 'side' => 'BUY', 'size' => 0.11 }])
    end

    it 'rejects invalid strings from custom decimal conversions even for ASCII JSON' do
      decimal_class = Class.new do
        def self.try_convert(_number)
          "\xFF"
        end
      end

      expect { described_class.parse('[{"size":0.11}]', decimal_class:) }
        .to raise_error(JSON::ParserError, 'Invalid Unicode in JSON string')
    end

    it 'rejects invalid nested strings and keys returned by permissive JSON parsers' do
      invalid = "\xED\xB0\x80"
      [[{ 'errors' => [invalid] }], [{ 'errors' => [{ invalid => 1 }] }]].each do |decoded|
        allow(JSON).to receive(:parse).and_return(decoded)
        expect { described_class.parse('[{"errors":["\u00FF"]}]') }.to raise_error(JSON::ParserError)
      end
    end

    it 'stops checking object entries after an invalid nested value' do
      later = +'valid'
      decoded = { 'first' => {}, 'nested' => { 'name' => "\xED\xB0\x80" }, 'last' => later }
      allow(JSON).to receive(:parse).and_return(decoded)
      expect(later).not_to receive(:valid_encoding?)

      expect { described_class.parse('{"nested":{"name":"é"}}') }
        .to raise_error(JSON::ParserError, 'Invalid Unicode in JSON string')
    end

    it 'decodes adjacent surrogate pairs with mixed-case hex digits' do
      expect(described_class.parse('"\uD83D\uDE00\ud83d\ude01"')).to eq('😀😁')
    end

    ['\uD800', '\uDC00', '\uD800\u0041'].each do |escape|
      it "rejects #{escape} after a valid pair before decoding" do
        expect(JSON).not_to receive(:parse)
        expect { described_class.parse(%("\\uD83D\\uDE00#{escape}")) }
          .to raise_error(JSON::ParserError, 'Unpaired Unicode surrogate')
      end
    end

    it 'preserves escaped backslashes next to surrogate pairs' do
      expect(described_class.parse('"\\\\uDC00\\\\\uD83D\uDE00"')).to eq('\\uDC00\\😀')
    end

    it 'preserves URLs and comment markers after escaped quotes and consecutive backslashes' do
      values = ['https://example.com', '"/*text*/"', '\\\\"//text', 'end\\', '//text']
      expect(described_class.parse(JSON.generate(values))).to eq(values)
    end

    it 'preserves an escaped final slash after multibyte text' do
      expect(described_class.parse('["€\\/","tail"]')).to eq(['€/', 'tail'])
    end

    ['/*comment*/', "//comment\n"].each do |comment|
      it "rejects #{comment.inspect} outside strings without backslashes" do
        json = %(["https://example.com"#{comment}])
        expect(JSON).not_to receive(:parse)
        expect { described_class.parse(json) }.to raise_error(JSON::ParserError, 'Unexpected slash outside JSON string')
      end

      it "rejects #{comment.inspect} between an escaped slash and a URL" do
        json = %([ "€\\/", #{comment}"https://example.com" ])
        expect(JSON.parse(json)).to eq(['€/', 'https://example.com'])
        expect { described_class.parse(json) }.to raise_error(JSON::ParserError, 'Unexpected slash outside JSON string')
      end

      it "rejects #{comment.inspect} after a URL and an escaped quote" do
        value = 'https://example.com/€"'
        json = "[#{JSON.generate(value)}#{comment}]"
        expect(JSON.parse(json)).to eq([value])
        expect { described_class.parse(json) }.to raise_error(JSON::ParserError)
      end

      it "rejects #{comment.inspect} after a string ending in a backslash" do
        json = "[#{JSON.generate('end\\')}#{comment}]"
        expect(JSON.parse(json)).to eq(['end\\'])
        expect { described_class.parse(json) }.to raise_error(JSON::ParserError)
      end
    end
  end
end
