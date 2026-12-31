# frozen_string_literal: true

require 'spec_helper'

describe Bitflyer::HTTP::Private::Client, 'order encoding' do
  let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
  let(:condition) { { product_code: 'BTC_JPY', condition_type: 'MARKET', side: 'BUY', size: 1 } }
  let(:transport) { Bitflyer::HTTP.const_get(:Transport) }

  describe 'invalid orders' do
    before { expect(transport).not_to receive(:start) }

    it 'requires a price for an encoded LIMIT child order' do
      expect { client.send_child_order(child_order_type: 'LIMIT'.encode('UTF-16LE'), side: 'BUY', size: 1) }
        .to raise_error(ArgumentError, 'price is required for LIMIT orders')
    end

    it 'checks the condition count for an encoded parent order method' do
      expect { client.send_parent_order(order_method: 'IFD'.encode('UTF-16LE'), parameters: [condition]) }
        .to raise_error(ArgumentError, 'IFD requires exactly 2 in parameters (got 1)')
    end

    it 'requires both prices for an encoded STOP_LIMIT condition' do
      stop = condition.merge(condition_type: 'STOP_LIMIT'.encode('UTF-16LE'), price: 100)
      expect { client.send_parent_order(parameters: [stop]) }
        .to raise_error(ArgumentError, 'trigger_price is required in a parent order condition')
    end

    it 'checks numeric fields with encoded keys' do
      invalid = condition.merge('price'.encode('UTF-16LE') => 'bad')
      expect { client.send_parent_order(parameters: [invalid]) }
        .to raise_error(ArgumentError, 'price must be an Integer or a finite Float')
    end

    it 'rejects keys that collide after transcoding' do
      duplicate = condition.merge('size'.encode('UTF-16LE') => 2)
      expect { client.send_parent_order(parameters: [duplicate]) }
        .to raise_error(ArgumentError, 'duplicate parent order condition key: size')
    end

    it 'rejects invalid UTF-8' do
      expect { client.send_child_order(child_order_type: "\xFF", side: 'BUY', size: 1) }
        .to raise_error(ArgumentError)
    end

    it 'rejects keys that cannot be transcoded to UTF-8' do
      invalid = condition.merge("\xFF".b => 1)
      expect { client.send_parent_order(parameters: [invalid]) }.to raise_error(ArgumentError)
    end
  end

  it 'posts the same JSON for encoded and UTF-8 orders' do
    http = instance_double(Net::HTTP)
    response = instance_double(Net::HTTPOK, code: '200', body: '{}')
    allow(transport).to receive(:start).and_return(http)
    bodies = []
    allow(http).to receive(:request) do |request|
      bodies << request.body
      response
    end

    %w[UTF-8 UTF-16LE].each do |encoding|
      client.send_child_order(child_order_type: 'LIMIT'.encode(encoding), side: 'BUY', size: 1, price: 100)
      limit = condition.merge(condition_type: 'LIMIT'.encode(encoding), price: 100)
      encoded = limit.transform_keys { |key| key.to_s.encode(encoding) }
      client.send_parent_order(order_method: 'SIMPLE'.encode(encoding), parameters: [encoded])
    end

    expect(bodies.size).to eq(4)
    expect(bodies.last(2)).to eq(bodies.first(2))
  end
end
