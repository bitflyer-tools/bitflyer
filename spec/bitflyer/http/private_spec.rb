# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'

describe Bitflyer::HTTP::Private::Client do
  shared_examples 'order time in force' do
    let(:http) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '{}') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(response)
    end

    {
      'defaults to GTC when the keyword is omitted' => [{}, { 'time_in_force' => 'GTC' }],
      'omits the JSON field when the keyword is nil' => [{ time_in_force: nil }, {}],
      'serializes the supplied string' => [{ time_in_force: 'IOC' }, { 'time_in_force' => 'IOC' }]
    }.each do |description, (options, expected)|
      it description do
        place_order.call(**options)

        expect(http).to have_received(:request) do |request|
          expect(JSON.parse(request.body).slice('time_in_force')).to eq(expected)
        end
      end
    end
  end

  describe 'GET requests with an explicit nil product code' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(instance_double(Net::HTTPOK, code: '200', body: '[]'))
    end

    {
      child_orders: 'getchildorders',
      parent_orders: 'getparentorders',
      executions: 'getexecutions',
      positions: 'getpositions',
      trading_commission: 'gettradingcommission'
    }.each do |method, endpoint|
      it "omits product_code for ##{method}" do
        client.public_send(method, product_code: nil)

        expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: "/v1/me/#{endpoint}"))
      end
    end

    it 'omits product_code when consuming the execution enumerator' do
      client.each_execution(product_code: nil, count: 10).to_a

      expect(http).to have_received(:request)
        .with(have_attributes(method: 'GET', path: '/v1/me/getexecutions?count=10'))
    end

    it 'omits product_code when iterating over executions with a block' do
      client.each_execution(product_code: nil) { |execution| execution }

      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/me/getexecutions'))
    end
  end

  describe '#executions' do
    it 'signs after connecting and refreshes the signature when retrying an interrupted response' do
      client = Bitflyer.http_private_client('test_key', 'test_secret')
      http = instance_double(Net::HTTP)
      response = instance_double(Net::HTTPOK, code: '200', body: '[{"id":1}]')
      path = '/v1/me/getexecutions?product_code=BTC_JPY'
      attempts = []
      now = Time.at(990)

      allow(Time).to receive(:now) { now }
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start) do
        now += 10
        http
      end
      expect(http).to receive(:request).with(have_attributes(method: 'GET', path: path)).twice do |request|
        attempts << [request['ACCESS-TIMESTAMP'], request['ACCESS-SIGN']]
        if attempts.one?
          now += 5
          raise EOFError
        end
        response
      end

      expect(client.executions).to eq([{ 'id' => 1 }])
      expect(attempts).to eq(%w[1000 1005].map do |timestamp|
        [timestamp, OpenSSL::HMAC.hexdigest('SHA256', 'test_secret', "#{timestamp}GET#{path}")]
      end)
    end
  end

  describe '#positions' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: body) }
    let(:body) { '[{"product_code":"FX_BTC_JPY","side":"BUY","size":0.25}]' }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(response)
      allow(Time).to receive(:now).and_return(Time.at(1_000_000))
    end

    it 'returns parsed positions for the default CFD product' do
      expect(client.positions).to eq([{ 'product_code' => 'FX_BTC_JPY', 'side' => 'BUY', 'size' => 0.25 }])
      expect(http).to have_received(:request).with(
        have_attributes(method: 'GET', path: '/v1/me/getpositions?product_code=FX_BTC_JPY')
      )
    end

    context 'when the API rejects the requested product' do
      let(:body) { '{"error":"Invalid product code"}' }
      let(:response) { instance_double(Net::HTTPBadRequest, code: '400', body: body) }

      it 'forwards the product code and exposes the HTTP error' do
        expect { client.positions(product_code: 'UNKNOWN') }
          .to raise_error(Bitflyer::HTTP::ResponseError, 'bitFlyer API returned HTTP 400') { |error|
            expect(error).to have_attributes(status: 400, body: body)
          }
        expect(http).to have_received(:request).with(
          have_attributes(method: 'GET', path: '/v1/me/getpositions?product_code=UNKNOWN')
        )
      end
    end
  end

  describe '#send_child_order' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:order) { { child_order_type: 'MARKET', side: 'BUY', size: 0.1 } }

    it_behaves_like 'order time in force' do
      let(:place_order) { ->(**options) { client.send_child_order(**order, **options) } }
    end

    it 'surfaces a read timeout without replaying the order and reconnects for the next lookup' do
      http = instance_double(Net::HTTP)
      replacement = instance_double(Net::HTTP)
      response = instance_double(Net::HTTPOK, code: '200', body: '[{"child_order_id":"JFX-1"}]')
      allow(Time).to receive(:now).and_return(Time.at(1000))
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http, replacement)
      expect(http).to receive(:request)
        .with(have_attributes(method: 'POST', path: '/v1/me/sendchildorder')).once.and_raise(Net::ReadTimeout)
      expect(http).to receive(:finish).once

      expect { client.send_child_order(**order) }.to raise_error(Net::ReadTimeout)

      expect(replacement).to receive(:request)
        .with(have_attributes(method: 'GET', path: '/v1/me/getchildorders?product_code=BTC_JPY')).and_return(response)
      expect(client.child_orders).to eq([{ 'child_order_id' => 'JFX-1' }])
    end

    %i[child_order_type side size].each do |field|
      it "rejects an omitted #{field} before making an HTTP request" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.send_child_order(**order.reject { |key, _| key == field }) }
          .to raise_error(ArgumentError, "missing keyword: :#{field}")
      end

      it "rejects a nil #{field} before making an HTTP request" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.send_child_order(**order, field => nil) }
          .to raise_error(ArgumentError, "#{field} is required")
      end
    end

    it 'rejects a nil product_code before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect { client.send_child_order(**order, product_code: nil) }
        .to raise_error(ArgumentError, 'product_code is required')
    end

    %i[LIMIT MARKET].each do |order_type|
      it "rejects #{order_type.inspect} before posting a child order" do
        connection = instance_double(Bitflyer::HTTP::Connection)
        allow(Bitflyer::HTTP::Connection).to receive(:new)
          .with('test_key', 'test_secret', decimal_class: nil).and_return(connection)
        expect(connection).not_to receive(:post)

        expect { client.send_child_order(**order, child_order_type: order_type) }
          .to raise_error(ArgumentError, 'child_order_type must be a String')
      end
    end

    [{}, { price: nil }].each do |price_option|
      it "rejects a limit order with #{price_option.empty? ? 'an omitted' : 'a nil'} price before dispatch" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.send_child_order(**order, child_order_type: 'LIMIT', **price_option) }
          .to raise_error(ArgumentError, 'price is required for LIMIT orders')
      end
    end

    {
      'MARKET' => {},
      'LIMIT' => { price: 30_000 }
    }.each do |order_type, price_option|
      it "posts a complete #{order_type} order" do
        http = instance_double(Net::HTTP)
        response = instance_double(Net::HTTPOK, code: '200', body: '{"child_order_acceptance_id":"123"}')
        allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
        params = order.merge(child_order_type: order_type, **price_option)
        expect(http).to receive(:request) do |request|
          expect(request).to be_an_instance_of(Net::HTTP::Post)
          expect(request.path).to eq('/v1/me/sendchildorder')
          expect(JSON.parse(request.body)).to eq(
            params.merge(product_code: 'BTC_JPY', time_in_force: 'GTC').transform_keys(&:to_s)
          )
          response
        end

        expect(client.send_child_order(**params)).to eq('child_order_acceptance_id' => '123')
      end
    end
  end

  describe '#each_execution' do
    it 'yields fills to a block and forwards order filters on every page' do
      connection = instance_double(Bitflyer::HTTP::Connection)
      allow(Bitflyer::HTTP::Connection).to receive(:new)
        .with('test_key', 'test_secret', decimal_class: nil).and_return(connection)
      client = Bitflyer.http_private_client('test_key', 'test_secret')
      filters = {
        product_code: 'ETH_JPY', count: 2, after: 20,
        child_order_id: 'order-id', child_order_acceptance_id: 'acceptance-id'
      }
      fill = { 'id' => 40 }
      last_fill = { 'id' => 21 }
      expect(connection).to receive(:get).with('/v1/me/getexecutions', filters.merge(before: 50))
                                         .ordered.and_return(Bitflyer::HTTP::Response.new([fill]))
      expect(connection).to receive(:get).with('/v1/me/getexecutions', filters.merge(before: 40))
                                         .ordered.and_return(Bitflyer::HTTP::Response.new([last_fill]))

      fills = []
      client.each_execution(**filters, before: 50) { |execution| fills << execution }

      expect(fills).to eq([fill, last_fill])
    end
  end

  describe '#each_balance_history' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }
    let(:path) { '/v1/me/getbalancehistory' }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
    end

    it 'skips the request for adjacent exclusive bounds' do
      expect(http).not_to receive(:request)

      expect(client.each_balance_history(before: 101, after: 100).to_a).to be_empty
    end

    it 'fetches on demand, preserves response order, and advances the cursor using the lowest ID' do
      filters = '?currency_code=BTC&count=2'
      first_request = have_attributes(path: "#{path}#{filters}&before=100&after=50")
      second_request = have_attributes(path: "#{path}#{filters}&before=90&after=50")
      allow(http).to receive(:request)
        .with(first_request)
        .and_return(instance_double(Net::HTTPOK, code: '200', body: '[{"id":90},{"id":95}]'))
      allow(http).to receive(:request).with(second_request)
                                      .and_return(instance_double(Net::HTTPOK, code: '200', body: '[{"id":80}]'))

      history = client.each_balance_history(currency_code: 'BTC', count: 2, before: 100, after: 50, max_pages: 2)

      expect(history).to be_an(Enumerator)
      expect(http).not_to have_received(:request)
      expect(history.next).to eq('id' => 90)
      expect(history.next).to eq('id' => 95)
      expect(http).not_to have_received(:request).with(second_request)
      expect(history.next).to eq('id' => 80)
      expect { history.next }.to raise_error(StopIteration)
      expect(http).to have_received(:request).with(first_request).once
      expect(http).to have_received(:request).with(second_request).once
    end

    { 100 => 'before', 101 => 'before', 90 => 'after', 89 => 'after' }.each do |id, bound|
      it "rejects the entire advancing page when ID #{id} violates #{bound}" do
        allow(client).to receive(:balance_history).and_return(
          [{ 'id' => 105 }, { 'id' => 100 }], [{ 'id' => 95 }, { 'id' => id }]
        )

        yielded = []
        expect { client.each_balance_history(after: 90) { |entry| yielded << entry.fetch('id') } }
          .to raise_error(Bitflyer::HTTP::HistoryIdRangeError, /#{bound}/)
        expect(yielded).to eq([105, 100])
      end
    end

    it 'replays a partial page before resuming from the completed page minimum' do
      filters = "#{path}?currency_code=JPY&count=2"
      allow(http).to receive(:request)
        .with(have_attributes(path: "#{filters}&before=100"))
        .and_return(instance_double(Net::HTTPOK, code: '200', body: '[{"id":90},{"id":95}]'))
      allow(http).to receive(:request).with(have_attributes(path: "#{filters}&before=90"))
                                      .and_return(instance_double(Net::HTTPOK, code: '200', body: '[{"id":80}]'))
      options = { currency_code: 'JPY', count: 2, max_pages: 1 }
      processed_ids = [client.each_balance_history(**options, before: 100).first.fetch('id')]

      replayed_ids = client.each_balance_history(**options, before: 100).map { |entry| entry.fetch('id') }
      expect(replayed_ids - processed_ids).to eq([95])

      completed_page_cursor = replayed_ids.min
      older_entries = client.each_balance_history(**options, before: completed_page_cursor).to_a
      expect(older_entries).to eq([{ 'id' => 80 }])
    end

    it 'yields to a block and stops when the API returns an empty page' do
      expect(http).to receive(:request).with(have_attributes(path: path)).ordered
                                       .and_return(instance_double(Net::HTTPOK, code: '200', body: '[{"id":90}]'))
      expect(http).to receive(:request).with(have_attributes(path: "#{path}?before=90")).ordered
                                       .and_return(instance_double(Net::HTTPOK, code: '200', body: '[]'))

      entries = []
      result = client.each_balance_history { |entry| entries << entry }

      expect(result).to be_nil
      expect(entries).to eq([{ 'id' => 90 }])
    end

    it 'does not make a request when the budget is zero' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)

      expect(client.each_balance_history(max_pages: 0).to_a).to be_empty
    end

    it 'propagates HTTP errors' do
      expect(http).to receive(:request).with(have_attributes(path: path))
                                       .and_return(instance_double(Net::HTTPForbidden, code: '403', body: 'Forbidden'))

      expect { client.each_balance_history.to_a }.to raise_error(Bitflyer::HTTP::ResponseError) do |error|
        expect(error).to have_attributes(status: 403, body: 'Forbidden')
      end
    end
  end

  describe '#child_orders' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(instance_double(Net::HTTPOK, code: '200', body: '[]'))
    end

    it 'passes the child order ID' do
      client.child_orders(child_order_id: 'JOR20150707-084555-022523')
      expect(http).to have_received(:request).with(
        have_attributes(path: '/v1/me/getchildorders?product_code=BTC_JPY&child_order_id=JOR20150707-084555-022523')
      )
    end

    it 'passes the child order acceptance ID' do
      client.child_orders(child_order_acceptance_id: 'JRF20150707-084552-031927')
      path = '/v1/me/getchildorders?product_code=BTC_JPY&child_order_acceptance_id=JRF20150707-084552-031927'
      expect(http).to have_received(:request).with(have_attributes(path: path))
    end

    it 'requests active child orders without pagination cursors' do
      client.child_orders(product_code: 'BTC_JPY', child_order_state: 'ACTIVE')

      path = '/v1/me/getchildorders?product_code=BTC_JPY&child_order_state=ACTIVE'
      expect(http).to have_received(:request).with(have_attributes(path: path))
    end

    it 'preserves the default query without ID filters' do
      client.child_orders
      expect(http).to have_received(:request).with(have_attributes(path: '/v1/me/getchildorders?product_code=BTC_JPY'))
    end
  end

  describe '#parent_orders' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '[{"id":75,"parent_order_state":"ACTIVE"}]') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(response)
      allow(Time).to receive(:now).and_return(Time.at(1_000_000))
    end

    it 'requests the default product without optional filters' do
      client.parent_orders

      expect(http).to have_received(:request).with(
        an_instance_of(Net::HTTP::Get).and(have_attributes(path: '/v1/me/getparentorders?product_code=BTC_JPY'))
      )
    end

    it 'sends the product, state, and pagination filters and returns the parsed orders' do
      orders = client.parent_orders(product_code: 'ETH_JPY', count: 10, before: 100, after: 50,
                                    parent_order_state: 'ACTIVE')

      expect(orders).to eq([{ 'id' => 75, 'parent_order_state' => 'ACTIVE' }])
      expect(http).to have_received(:request) do |request|
        uri = URI.parse(request.path)
        expect(request).to be_an_instance_of(Net::HTTP::Get)
        expect(uri.path).to eq('/v1/me/getparentorders')
        expect(URI.decode_www_form(uri.query).to_h).to eq(
          'product_code' => 'ETH_JPY', 'count' => '10', 'before' => '100', 'after' => '50',
          'parent_order_state' => 'ACTIVE'
        )
      end
    end

    context 'when the API rejects the request' do
      let(:body) { '{"error":"Unauthorized"}' }
      let(:response) { instance_double(Net::HTTPUnauthorized, code: '401', body: body) }

      it 'raises a response error with the status and raw body' do
        expect do
          client.parent_orders
        end.to raise_error(Bitflyer::HTTP::ResponseError, 'bitFlyer API returned HTTP 401') { |error|
          expect(error).to have_attributes(status: 401, body: body)
        }
      end
    end
  end

  describe 'single-order requests' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:connection) { instance_double(Bitflyer::HTTP::Connection) }

    before do
      allow(Bitflyer::HTTP::Connection).to receive(:new)
        .with('test_key', 'test_secret', decimal_class: nil).and_return(connection)
    end

    shared_examples 'single identifier forwarding' do |method, verb, path, order_id, acceptance_id|
      [[order_id, acceptance_id], [acceptance_id, order_id]].each do |identifier, other_identifier|
        it "forwards only #{identifier} when supplied" do
          parameters = { identifier => 'identifier' }
          parameters[:product_code] = 'BTC_JPY' if verb == :post
          expect(connection).to receive(verb).with(path, parameters).twice
                                             .and_return(Bitflyer::HTTP::Response.new({}))

          expect(client.public_send(method, identifier => 'identifier')).to eq({})
          expect(client.public_send(method, identifier => 'identifier', other_identifier => nil)).to eq({})
        end
      end
    end

    {
      cancel_child_order: [:post, '/v1/me/cancelchildorder', :child_order_id, :child_order_acceptance_id],
      cancel_parent_order: [:post, '/v1/me/cancelparentorder', :parent_order_id, :parent_order_acceptance_id],
      parent_order: [:get, '/v1/me/getparentorder', :parent_order_id, :parent_order_acceptance_id]
    }.each do |method, (verb, path, order_id, acceptance_id)|
      describe "##{method}" do
        it 'rejects missing identifiers before dispatch' do
          expect(connection).not_to receive(verb)
          expect { client.public_send(method) }.to raise_error(ArgumentError, /exactly one/)
          expect { client.public_send(method, order_id => nil, acceptance_id => nil) }
            .to raise_error(ArgumentError, /exactly one/)
        end

        it 'rejects two identifiers before dispatch' do
          expect(connection).not_to receive(verb)
          expect { client.public_send(method, order_id => 'order-id', acceptance_id => 'acceptance-id') }
            .to raise_error(ArgumentError, /exactly one/)
        end

        include_examples 'single identifier forwarding', method, verb, path, order_id, acceptance_id

        next unless verb == :post

        it 'rejects a nil product_code before dispatch' do
          expect(connection).not_to receive(verb)
          parameters = { order_id => 'order-id', product_code: nil }
          expect { client.public_send(method, **parameters) }
            .to raise_error(ArgumentError, 'product_code is required')
        end
      end
    end
  end

  describe '#cancel_all_child_orders' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:connection) { instance_double(Bitflyer::HTTP::Connection) }

    before do
      allow(Bitflyer::HTTP::Connection).to receive(:new)
        .with('test_key', 'test_secret', decimal_class: nil).and_return(connection)
    end

    it 'rejects a nil product_code before dispatch' do
      expect(connection).not_to receive(:post)
      expect { client.cancel_all_child_orders(product_code: nil) }
        .to raise_error(ArgumentError, 'product_code is required')
    end

    it 'sends the default product code when omitted' do
      expect(connection).to receive(:post).with('/v1/me/cancelallchildorders', product_code: 'BTC_JPY')
                                          .and_return(Bitflyer::HTTP::Response.new({}))
      expect(client.cancel_all_child_orders).to eq({})
    end

    it 'sends the supplied product code' do
      expect(connection).to receive(:post).with('/v1/me/cancelallchildorders', product_code: 'ETH_JPY')
                                          .and_return(Bitflyer::HTTP::Response.new({}))
      expect(client.cancel_all_child_orders(product_code: 'ETH_JPY')).to eq({})
    end
  end

  describe '#withdraw' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:fields) { { bank_account_id: 1234, amount: 12_000 } }
    let(:http) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '{"message_id":"withdrawal-id"}') }

    %i[bank_account_id amount].each do |field|
      it "rejects a missing #{field} before posting" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.withdraw(**fields.except(field)) }.to raise_error(ArgumentError, /missing keyword: :#{field}/)
      end
    end

    %i[bank_account_id amount currency_code].each do |field|
      it "rejects a nil #{field} before posting" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.withdraw(**fields, field => nil) }.to raise_error(ArgumentError, "#{field} is required")
      end
    end

    [BigDecimal('12000'), Rational(12_000, 1), Complex(12_000, 0), '12000',
     Float::INFINITY, -Float::INFINITY, Float::NAN].each do |amount|
      it "rejects amount #{amount.inspect} before making an HTTP request" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.withdraw(**fields, amount: amount) }
          .to raise_error(ArgumentError, 'amount must be an Integer or a finite Float')
      end
    end

    [12_000, 12_000.5].each do |amount|
      it "sends #{amount.inspect} as a JSON number with the default currency" do
        allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
        expect(http).to receive(:request) do |request|
          expect(request).to be_a(Net::HTTP::Post)
          expect(request.path).to eq('/v1/me/withdraw')
          expect(JSON.parse(request.body)).to match(
            'currency_code' => 'JPY', 'bank_account_id' => 1234, 'amount' => eql(amount)
          )
          response
        end

        expect(client.withdraw(**fields, amount: amount)).to eq('message_id' => 'withdrawal-id')
      end
    end

    it 'includes the supplied two-factor authentication code' do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      expect(http).to receive(:request) do |request|
        expect(JSON.parse(request.body)).to include('code' => '012345')
        response
      end

      client.withdraw(**fields, code: '012345')
    end
  end

  describe '#send_child_order' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }

    it 'sends integer and floating-point order fields as JSON numbers' do
      http = instance_double(Net::HTTP)
      response = instance_double(Net::HTTPOK, code: '200', body: '{"child_order_acceptance_id":"123"}')
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      expect(http).to receive(:request) do |request|
        expect(request.path).to eq('/v1/me/sendchildorder')
        expect(JSON.parse(request.body)).to include(
          'price' => be_kind_of(Integer).and(eq(30_000)),
          'size' => be_kind_of(Float).and(eq(0.01)),
          'minute_to_expire' => be_kind_of(Integer).and(eq(60))
        )
        response
      end

      client.send_child_order(child_order_type: 'LIMIT', side: 'BUY', price: 30_000, size: 0.01, minute_to_expire: 60)
    end

    it 'rejects an invalid price before an invalid size or expiration' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect do
        client.send_child_order(child_order_type: 'LIMIT', side: 'BUY', price: '1', size: '1', minute_to_expire: false)
      end.to raise_error(ArgumentError, 'price must be an Integer or a finite Float')
    end

    it 'rejects a fractional expiration before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect { client.send_child_order(child_order_type: 'MARKET', side: 'BUY', size: 1, minute_to_expire: 1.5) }
        .to raise_error(ArgumentError, 'minute_to_expire must be an Integer')
    end

    [BigDecimal('0.01'), Rational(1, 100), '0.01', Float::INFINITY, Float::NAN].each do |size|
      it "rejects size #{size.inspect} before making an HTTP request" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.send_child_order(child_order_type: 'MARKET', side: 'BUY', size: size) }
          .to raise_error(ArgumentError, 'size must be an Integer or a finite Float')
      end
    end
  end

  describe '#send_parent_order' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:condition) { { product_code: 'BTC_JPY', condition_type: 'MARKET', side: 'BUY', size: 1 } }

    it_behaves_like 'order time in force' do
      let(:place_order) { ->(**options) { client.send_parent_order(parameters: [condition], **options) } }
    end

    it 'rejects a missing parameters keyword before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect { client.send_parent_order }.to raise_error(ArgumentError, /missing keyword: :parameters/)
    end

    it 'rejects a hash before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect do
        client.send_parent_order(parameters: condition)
      end.to raise_error(ArgumentError, 'parameters must be an array')
    end

    { nil => 1, 'SIMPLE' => 1, 'IFD' => 2, 'OCO' => 2, 'IFDOCO' => 3 }.each do |method, count|
      description = method || 'the default order method'
      order_options = method ? { order_method: method } : {}

      [count - 1, count + 1].each do |invalid_count|
        it "rejects #{invalid_count} conditions for #{description} before making an HTTP request" do
          expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)

          expect { client.send_parent_order(parameters: Array.new(invalid_count, condition), **order_options) }
            .to raise_error(ArgumentError,
                            "#{method || 'SIMPLE'} requires exactly #{count} in parameters (got #{invalid_count})")
        end
      end

      it "sends all #{count} conditions in input order for #{description}" do
        http = instance_double(Net::HTTP)
        response = instance_double(Net::HTTPOK, code: '200', body: '{}')
        parameters = Array.new(count) { |index| condition.merge(size: count - index) }
        allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
        expect(http).to receive(:request) do |request|
          expect(request).to be_a(Net::HTTP::Post)
          expect(request.path).to eq('/v1/me/sendparentorder')
          expect(JSON.parse(request.body, symbolize_names: true))
            .to eq({ time_in_force: 'GTC', parameters: parameters }.merge(order_options))
          response
        end

        client.send_parent_order(parameters: parameters, **order_options)
      end
    end

    it 'rejects an invalid request expiration before validating conditions' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      expect { client.send_parent_order(parameters: [nil], minute_to_expire: false) }
        .to raise_error(ArgumentError, 'minute_to_expire must be an Integer')
    end

    {
      trigger_price: [Float::INFINITY, 'trigger_price must be an Integer or a finite Float'],
      offset: [1.5, 'offset must be an Integer'],
      minute_to_expire: [nil, 'minute_to_expire must be an Integer']
    }.each do |field, (value, message)|
      it "rejects an invalid #{field} even when it is optional in the condition" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        expect { client.send_parent_order(parameters: [condition.merge(field => value)]) }
          .to raise_error(ArgumentError, message)
      end
    end

    it 'rejects a BigDecimal quantity in a string-keyed condition before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      parameters = [condition.transform_keys(&:to_s).merge('size' => BigDecimal('0.01'))]
      expect { client.send_parent_order(parameters: parameters) }
        .to raise_error(ArgumentError, 'size must be an Integer or a finite Float')
    end

    {
      'MARKET' => {},
      'LIMIT' => { price: 30_000 },
      'STOP' => { trigger_price: 29_000 },
      'STOP_LIMIT' => { price: 28_800, trigger_price: 29_000 },
      'TRAIL' => { offset: 100 }
    }.each do |type, extra_fields|
      required_fields = type == 'MARKET' ? %i[product_code condition_type side size] : extra_fields.keys
      required_fields.each do |field|
        it "rejects a #{type} condition missing #{field} before making an HTTP request" do
          expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
          incomplete = condition.merge(condition_type: type, **extra_fields).reject { |key, _| key == field }

          expect { client.send_parent_order(parameters: [condition, incomplete], order_method: 'IFD') }
            .to raise_error(ArgumentError, "#{field} is required in a parent order condition")
        end
      end
    end

    [0, -1].each do |offset|
      it "rejects a TRAIL offset of #{offset} before making an HTTP request" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
        trail = condition.merge(condition_type: 'TRAIL', offset: offset)

        expect { client.send_parent_order(parameters: [trail]) }
          .to raise_error(ArgumentError, 'offset must be a positive Integer')
      end
    end

    it 'rejects a nil required field in a string-keyed condition before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      incomplete = condition.transform_keys(&:to_s).merge('condition_type' => 'LIMIT', 'price' => nil)

      expect { client.send_parent_order(parameters: [incomplete]) }
        .to raise_error(ArgumentError, 'price is required in a parent order condition')
    end

    it 'rejects a non-hash condition before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)

      expect { client.send_parent_order(parameters: [nil]) }
        .to raise_error(ArgumentError, 'each parent order condition must be a hash')
    end

    it 'rejects duplicate condition keys before making an HTTP request' do
      expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)
      duplicate = condition.merge(condition_type: 'LIMIT', 'condition_type' => 'MARKET')

      expect { client.send_parent_order(parameters: [duplicate]) }
        .to raise_error(ArgumentError, 'duplicate parent order condition key: condition_type')
    end

    it 'serializes symbol-keyed, string-keyed, and mixed-keyed conditions as a JSON array' do
      http = instance_double(Net::HTTP)
      response = instance_double(Net::HTTPOK, code: '200', body: '{"parent_order_acceptance_id":"123"}')
      symbol_trail = condition.merge(condition_type: 'TRAIL', offset: 1)
      string_trail = condition.transform_keys(&:to_s).merge('condition_type' => 'TRAIL', 'offset' => 100)
      mixed = { product_code: 'BTC_JPY', 'condition_type' => 'STOP_LIMIT', side: 'BUY', 'size' => 1,
                price: 28_800, 'trigger_price' => 29_000 }.freeze
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      expect(http).to receive(:request) do |request|
        expect(request.path).to eq('/v1/me/sendparentorder')
        expected_body = JSON.generate(
          'order_method' => 'IFDOCO',
          'time_in_force' => 'GTC',
          'parameters' => [symbol_trail.transform_keys(&:to_s), string_trail, mixed.transform_keys(&:to_s)]
        )
        expect(request.body).to eq(expected_body)
        response
      end

      expect(client.send_parent_order(parameters: [symbol_trail, string_trail, mixed], order_method: 'IFDOCO'))
        .to eq('parent_order_acceptance_id' => '123')
    end
  end

  describe 'account information requests' do
    let(:client) { Bitflyer.http_private_client('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(Time).to receive(:now).and_return(Time.at(1_000_000))
    end

    {
      permissions: ['/v1/me/getpermissions', ['/v1/me/getbalance']],
      balance: ['/v1/me/getbalance', [{ 'currency_code' => 'JPY', 'amount' => 1000, 'available' => 900 }]],
      collateral: ['/v1/me/getcollateral', { 'collateral' => 1000, 'require_collateral' => 100 }],
      addresses: ['/v1/me/getaddresses', [{ 'currency_code' => 'BTC', 'address' => 'example-address' }]],
      bank_accounts: ['/v1/me/getbankaccounts', [{ 'id' => 1, 'bank_name' => 'Example Bank' }]]
    }.each do |method, (path, payload)|
      it "signs the GET request and returns the parsed response for ##{method}" do
        signature = OpenSSL::HMAC.hexdigest('SHA256', 'test_secret', "1000000GET#{path}")
        response = instance_double(Net::HTTPOK, code: '200', body: JSON.generate(payload))

        expect(http).to receive(:request) do |request|
          expect(request).to have_attributes(method: 'GET', path: path)
          expect(request['ACCESS-KEY']).to eq('test_key')
          expect(request['ACCESS-TIMESTAMP']).to eq('1000000')
          expect(request['ACCESS-SIGN']).to eq(signature)
          response
        end

        expect(client.public_send(method)).to eq(payload)
      end
    end
  end

  describe 'history pagination' do
    let(:client) { described_class.new('test_key', 'test_secret') }
    let(:http) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '[{"id":75}]') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(response)
    end

    it 'filters withdrawals by message ID' do
      client.withdrawals(message_id: 'example')
      expect(http).to have_received(:request).with(
        an_instance_of(Net::HTTP::Get).and(have_attributes(path: '/v1/me/getwithdrawals?message_id=example'))
      )
    end

    it 'signs the collateral history query and returns the parsed records' do
      path = '/v1/me/getcollateralhistory?count=10&before=100&after=50'
      records = [
        { 'id' => 75, 'currency_code' => 'JPY', 'change' => -6, 'amount' => 994,
          'reason_code' => 'CLEARING_COLL', 'date' => '2024-04-15T02:37:41.327' }
      ]
      allow(response).to receive(:body).and_return(JSON.generate(records))
      expect(http).to receive(:request) do |request|
        expect(request).to be_an_instance_of(Net::HTTP::Get)
        expect(request.path).to eq(path)
        expect(request['ACCESS-KEY']).to eq('test_key')
        timestamp = request['ACCESS-TIMESTAMP']
        expect(timestamp).to match(/\A\d+\z/)
        signature = OpenSSL::HMAC.hexdigest('SHA256', 'test_secret', "#{timestamp}GET#{path}")
        expect(request['ACCESS-SIGN']).to eq(signature)
        response
      end

      expect(client.collateral_history(count: 10, before: 100, after: 50)).to eq(records)
    end

    {
      coin_ins: '/v1/me/getcoinins',
      coin_outs: '/v1/me/getcoinouts',
      deposits: '/v1/me/getdeposits',
      withdrawals: '/v1/me/getwithdrawals',
      collateral_history: '/v1/me/getcollateralhistory'
    }.each do |method, path|
      describe "##{method}" do
        it 'requests the default page without a query string' do
          expect(client.public_send(method)).to eq([{ 'id' => 75 }])
          expect(http).to have_received(:request).with(an_instance_of(Net::HTTP::Get).and(have_attributes(path: path)))
        end

        it 'sends all supplied pagination parameters' do
          client.public_send(method, count: 10, before: 100, after: 50)
          expect(http).to have_received(:request).with(
            have_attributes(path: "#{path}?count=10&before=100&after=50")
          )
        end

        it 'omits unspecified pagination parameters' do
          client.public_send(method, before: 100)
          expect(http).to have_received(:request).with(have_attributes(path: "#{path}?before=100"))
        end
      end
    end
  end
end
