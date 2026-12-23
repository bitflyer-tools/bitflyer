# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer.const_get(:JsonParser) do
  describe '.parse' do
    before do
      allow(JSON).to receive(:parse).and_wrap_original do |parse, source, **options|
        parse.call(source, allow_comments: true, **options)
      end
    end

    it 'preserves URLs and comment markers after escaped quotes and consecutive backslashes' do
      values = ['https://example.com', '"/*text*/"', '\\\\"//text', 'end\\', '//text']
      expect(described_class.parse(JSON.generate(values))).to eq(values)
    end

    ['/*comment*/', "//comment\n"].each do |comment|
      it "rejects #{comment.inspect} after a string ending in a backslash" do
        json = "[#{JSON.generate('end\\')}#{comment}]"
        expect(JSON.parse(json)).to eq(['end\\'])
        expect { described_class.parse(json) }.to raise_error(JSON::ParserError)
      end
    end
  end
end
