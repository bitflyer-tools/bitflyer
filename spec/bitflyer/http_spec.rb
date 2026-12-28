# frozen_string_literal: true

require 'spec_helper'
require 'bigdecimal'

describe Bitflyer::HTTP::Connection do
  describe '#initialize' do
    it 'stores the base URI' do
      connection = described_class.new(nil, nil)
      uri = connection.instance_variable_get(:@uri)
      expect(uri.to_s).to eq('https://api.bitflyer.jp')
    end
  end

  describe '#get' do
    let(:connection) { described_class.new('test_key', 'test_secret') }
    let(:response_body) { '{"status":"ok"}' }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: response_body) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start) do |_host, _port, **_opts|
        http = double('http')
        allow(http).to receive(:request).and_return(http_response)
        http
      end
      allow(Time).to receive_message_chain(:now, :to_i).and_return(1_000_000)
    end

    it 'returns a Response with parsed JSON body' do
      result = connection.get('/v1/gethealth')
      expect(result.body).to eq({ 'status' => 'ok' })
    end

    context 'when the response contains JSON numbers' do
      let(:response_body) { '[42,-20.5000]' }

      it 'returns integers and floats by default' do
        expect(connection.get('/v1/example').body).to match([an_instance_of(Integer), an_instance_of(Float)])
      end
    end

    context 'when decimal precision is configured' do
      let(:connection) { described_class.new(nil, nil, decimal_class: BigDecimal) }
      let(:response_body) { '["//text",0.1234567890123456789]' }

      it 'preserves decimal precision alongside comment markers in strings' do
        expect(connection.get('/v1/example').body).to eql(['//text', BigDecimal('0.1234567890123456789')])
      end
    end

    context 'when the JSON contains multibyte UTF-8' do
      let(:response_body) { '{"\uD83D\uDE00":"¥"}'.b }

      it 'parses the response as UTF-8' do
        expect(connection.get('/v1/example').body).to eq('😀' => '¥')
      end
    end

    ['{"errors":[{"name":"\uDC00"}]}', '[{"\udfff":1}]', '"\uD800\u0041"'].each do |body|
      context "when the response contains an unpaired surrogate in #{body}" do
        let(:response_body) { body.b }

        it 'preserves the original body' do
          expect(connection.get('/v1/example').body).to eq(response_body)
        end
      end
    end

    context 'when a JSON value contains invalid UTF-8' do
      let(:response_body) { %({"x":"\xff"}).b }

      it 'preserves the original bytes' do
        expect(connection.get('/v1/example').body).to eq(response_body)
      end
    end

    context 'when a JSON key contains invalid UTF-8 and a decimal class is configured' do
      let(:connection) { described_class.new(nil, nil, decimal_class: BigDecimal) }
      let(:response_body) { %({"\xff":1.5}).b }

      it 'preserves the original bytes' do
        expect(connection.get('/v1/example').body).to eq(response_body)
      end
    end

    context 'when the response body is invalid JSON' do
      let(:response_body) { '{"status":' }

      it 'returns the original response body' do
        expect(connection.get('/v1/gethealth').body).to eq(response_body)
      end
    end

    context 'when a JSON key contains an unknown escape' do
      let(:response_body) { '[{"\id":123}]' }

      it 'preserves the original body instead of creating a pagination cursor' do
        expect(connection.get('/v1/executions').body).to eq(response_body)
      end
    end

    context 'when JSON contains escaped backslashes, quotes and Unicode escapes' do
      let(:response_body) { '["\\\\q","\"","\u0061"]' }

      it 'decodes each escape once' do
        expect(connection.get('/v1/example').body).to eq(['\q', '"', 'a'])
      end
    end

    context 'when the JSON parser accepts comments by default' do
      before do
        allow(JSON).to receive(:parse).and_wrap_original do |parse, source, **options|
          parse.call(source, allow_comments: true, **options)
        end
      end

      context 'when the response contains a block comment' do
        let(:response_body) { '{"id":1/*comment*/}' }

        it 'returns the original response body' do
          expect(connection.get('/v1/example').body).to eq(response_body)
        end
      end

      context 'when a line comment precedes an empty array' do
        let(:response_body) { "// text\n[]" }

        it 'returns the original response body' do
          expect(connection.get('/v1/executions').body).to eq(response_body)
        end

        it 'raises a page type error during pagination' do
          expect { Bitflyer.http_public_client.each_execution.to_a }.to raise_error(TypeError, /Array, got String/)
        end
      end
    end

    context 'when JSON strings contain comment markers' do
      let(:values) { ['https://example.com', '"/*comment*/"', 'backslash\\', '// text'] }
      let(:response_body) { JSON.generate(values) }

      it 'parses the strings including escaped quotes and backslashes' do
        expect(connection.get('/v1/example').body).to eq(values)
      end
    end

    context 'when the JSON response body exceeds the nesting limit' do
      let(:response_body) { JSON.generate(101.times.reduce(0) { |value, _| [value] }, max_nesting: false) }

      it 'returns the original response body' do
        expect(connection.get('/v1/gethealth').body).to eq(response_body)
      end
    end
  end

  describe 'encoding optional parameters' do
    let(:connection) { described_class.new('test_key', 'test_secret') }
    let(:transport) { instance_double(Net::HTTP) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '{}') }
    let(:parameters) { { omitted: nil, flag: false, zero: 0 } }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport)
      allow(Time).to receive(:now).and_return(Time.at(1_000_000))
    end

    it 'omits nil and signs the encoded GET query with false and zero intact' do
      path = '/v1/example?flag=false&zero=0'
      signature = OpenSSL::HMAC.hexdigest('SHA256', 'test_secret', "1000000GET#{path}")
      expect(transport).to receive(:request).with(have_attributes(path: path)) do |request|
        expect(request['ACCESS-SIGN']).to eq(signature)
        response
      end

      connection.get('/v1/example', parameters)
    end

    it 'omits only top-level nil and signs the exact POST body' do
      path = '/v1/example'
      body = '{"flag":false,"zero":0,"nested":{"value":null}}'
      signature = OpenSSL::HMAC.hexdigest('SHA256', 'test_secret', "1000000POST#{path}#{body}")
      expect(transport).to receive(:request).with(have_attributes(path: path, body: body)) do |request|
        expect(request['ACCESS-SIGN']).to eq(signature)
        response
      end

      connection.post(path, parameters.merge(nested: { value: nil }))
    end
  end

  describe 'request deadlines under contention' do
    let(:connection) { described_class.new(nil, nil) }
    let(:response) { instance_double(Net::HTTPOK, code: '200', body: '{}') }
    let(:transport) { instance_double(Net::HTTP, finish: nil) }
    let(:active_request_started) { Queue.new }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport)
    end

    after do
      @active_request&.kill
      @active_request&.join
    end

    it 'times out while waiting without closing the active connection' do
      release = Queue.new
      allow(transport).to receive(:request).with(have_attributes(path: '/active')) do
        active_request_started << true
        release.pop
        response
      end
      allow(transport).to receive(:request).with(have_attributes(path: '/next')).and_return(response)
      start_active_request
      stub_const('Bitflyer::HTTP::REQUEST_TIMEOUT', 0.1)

      expect do
        Timeout.timeout(2) { connection.get('/queued') }
      end.to raise_error(Bitflyer::HTTP::RequestTimeoutError)
      expect(transport).not_to have_received(:finish)
      expect(transport).not_to have_received(:request).with(have_attributes(path: '/queued'))

      release << true
      expect(@active_request.value.body).to eq({})
      expect(connection.get('/next').body).to eq({})
      expect(Bitflyer::HTTP.const_get(:Transport)).to have_received(:start).once
    end

    it 'shares the remaining time between the queued GET and its retry' do
      stub_const('Bitflyer::HTTP::REQUEST_TIMEOUT', 0.75)
      allow(transport).to receive(:request).with(have_attributes(path: '/active')) do
        active_request_started << true
        sleep 0.45
        response
      end
      queued_request = have_attributes(path: '/queued')
      expect(transport).to receive(:request).with(queued_request).ordered do
        sleep 0.1
        raise EOFError
      end
      expect(transport).to receive(:request).with(queued_request).ordered do
        sleep 0.5
        response
      end
      start_active_request

      expect { connection.get('/queued') }.to raise_error(Bitflyer::HTTP::RequestTimeoutError)
      expect(@active_request.value.body).to eq({})
      expect(transport).to have_received(:finish).once
    end

    def start_active_request
      @active_request = Thread.new { connection.get('/active') }
      Timeout.timeout(2) { active_request_started.pop }
    end
  end

  it 'surfaces a certificate verification failure without retrying the initial GET' do
    client = Bitflyer.http_public_client
    error = OpenSSL::SSL::SSLError.new('certificate verify failed')
    expect(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).once.and_raise(error)

    expect { client.health }.to raise_error(error)
  end

  it 'surfaces an open timeout without retrying a GET on a reused transport' do
    client = Bitflyer.http_public_client
    response = instance_double(Net::HTTPOK, code: '200', body: '{"status":"ok"}')
    transport = instance_double(Net::HTTP)
    replacement = instance_double(Net::HTTP, request: response)
    allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport, replacement)
    expect(transport).to receive(:request).with(have_attributes(path: '/v1/gethealth')).ordered.and_return(response)
    expect(transport).to receive(:request)
      .with(have_attributes(path: '/v1/markets')).ordered
      .and_raise(Net::OpenTimeout, 'connection timed out')
    expect(transport).to receive(:finish).ordered

    expect(client.health).to eq('status' => 'ok')
    expect { client.markets }.to raise_error(Net::OpenTimeout, 'connection timed out')
    expect(replacement).not_to have_received(:request)

    expect(client.health).to eq('status' => 'ok')
    expect(replacement).to have_received(:request).with(have_attributes(path: '/v1/gethealth')).once
  end

  describe '#post' do
    let(:connection) { described_class.new('test_key', 'test_secret') }
    let(:response_body) { '{"child_order_acceptance_id":"123"}' }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: response_body) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start) do |_host, _port, **_opts|
        http = double('http')
        allow(http).to receive(:request).and_return(http_response)
        http
      end
      allow(Time).to receive_message_chain(:now, :to_i).and_return(1_000_000)
    end

    it 'returns a Response with parsed JSON body' do
      result = connection.post('/v1/me/sendchildorder', product_code: 'BTC_JPY')
      expect(result.body).to eq({ 'child_order_acceptance_id' => '123' })
    end
  end

  describe 'endpoint responses' do
    let(:response) { double('HTTP response', code: status, body: body) }

    before do
      transport = instance_double(Net::HTTP, request: response)
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport)
    end

    context 'when a GET endpoint returns a plain text response' do
      let(:status) { '200' }
      let(:body) { "OK\n" }

      it 'returns the original string' do
        expect(Bitflyer.http_public_client.health).to eq(body)
      end
    end

    context 'when cancellation returns an empty 200 response' do
      let(:status) { '200' }
      let(:body) { '' }

      it 'returns an empty string' do
        expect(Bitflyer.http_private_client('key', 'secret').cancel_all_child_orders).to eq('')
      end
    end

    context 'when cancellation returns an empty 503 response' do
      let(:status) { '503' }
      let(:body) { '' }

      it 'raises an error with the status and empty body' do
        expect do
          Bitflyer.http_private_client('key', 'secret').cancel_all_child_orders
        end.to raise_error(Bitflyer::HTTP::ResponseError) { |error|
          expect(error).to have_attributes(status: 503, body: '')
        }
      end
    end

    context 'when cancellation returns 204 with no body' do
      let(:status) { '204' }
      let(:body) { nil }

      it 'returns nil' do
        expect(Bitflyer.http_private_client('key', 'secret').cancel_all_child_orders).to be_nil
      end
    end

    context 'when a GET endpoint returns an error with a JSON body' do
      let(:status) { '429' }
      let(:body) { '{"error":"Too many requests"}' }

      it 'raises the same error with the raw body' do
        expect do
          Bitflyer.http_public_client.health
        end.to raise_error(Bitflyer::HTTP::ResponseError) { |error|
          expect(error).to have_attributes(status: 429, body: body)
        }
      end
    end
  end

  describe 'public Crypto CFD funding requests' do
    let(:client) { Bitflyer.http_public_client }
    let(:transport) { instance_double(Net::HTTP) }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport)
    end

    def stub_funding_request(path, query, body)
      response = instance_double(Net::HTTPOK, code: '200', body: JSON.generate(body))
      expect(transport).to receive(:request) do |request|
        uri = URI.parse(request.path)
        expect(request.method).to eq('GET')
        expect(uri.path).to eq(path)
        expect(URI.decode_www_form(uri.query)).to match_array(query.to_a)
        expect(request.to_hash.keys.grep(/\Aaccess-/)).to be_empty
        response
      end
    end

    it 'returns the upcoming rate and settlement time' do
      body = { 'current_funding_rate' => -0.00375, 'next_funding_rate_settledate' => '2024-04-15T13:00:00' }
      stub_funding_request('/v1/getfundingrate', { 'product_code' => 'FX_BTC_JPY' }, body)

      expect(client.funding_rate(product_code: 'FX_BTC_JPY')).to eq(body)
    end

    it 'passes all history filters and preserves the response order and fields' do
      from = '2024-04-14T00:00:00'
      to = '2024-04-16T00:00:00'
      body = [
        { 'calculation_date' => '2024-04-15T05:00:00', 'settlement_date' => '2024-04-15T13:00:00', 'rate' => -0.00375 },
        { 'calculation_date' => '2024-04-14T21:00:00', 'settlement_date' => '2024-04-15T05:00:00', 'rate' => 0.00125 }
      ]
      query = { 'product_code' => 'FX_BTC_JPY', 'from' => from, 'to' => to, 'count' => '10' }
      stub_funding_request('/v1/getfundingratehistory', query, body)

      expect(client.funding_rate_history(product_code: 'FX_BTC_JPY', from: from, to: to, count: 10)).to eq(body)
    end

    it 'omits unset history filters and returns an empty history as an array' do
      stub_funding_request('/v1/getfundingratehistory', { 'product_code' => 'FX_BTC_JPY' }, [])

      expect(client.funding_rate_history(product_code: 'FX_BTC_JPY')).to eq([])
    end

    %i[funding_rate funding_rate_history].each do |method|
      it "rejects a nil product code for #{method} before opening an HTTP connection" do
        expect(Bitflyer::HTTP.const_get(:Transport)).not_to receive(:start)

        expect do
          client.public_send(method, product_code: nil)
        end.to raise_error(ArgumentError, 'product_code is required')
      end
    end
  end

  describe 'sign_request (via get)' do
    let(:connection) { described_class.new('test_key', 'test_secret') }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: '{}') }
    let(:captured_request) { nil }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start) do |_host, _port, **_opts|
        http = double('http')
        allow(http).to receive(:request) do |req|
          @captured_request = req
          http_response
        end
        http
      end
      allow(Time).to receive_message_chain(:now, :to_i).and_return(1_000_000)
    end

    it 'adds ACCESS-KEY header' do
      connection.get('/v1/me/getbalance')
      expect(@captured_request['ACCESS-KEY']).to eq('test_key')
    end

    it 'adds ACCESS-TIMESTAMP header' do
      connection.get('/v1/me/getbalance')
      expect(@captured_request['ACCESS-TIMESTAMP']).to eq('1000000')
    end

    it 'adds a valid HMAC-SHA256 ACCESS-SIGN header' do
      connection.get('/v1/me/getbalance')

      expected_text = '1000000GET/v1/me/getbalance'
      expected_sign = OpenSSL::HMAC.hexdigest('sha256', 'test_secret', expected_text)
      expect(@captured_request['ACCESS-SIGN']).to eq(expected_sign)
    end

    it 'includes query string in signature' do
      connection.get('/v1/board', product_code: 'BTC_JPY')

      expected_text = '1000000GET/v1/board?product_code=BTC_JPY'
      expected_sign = OpenSSL::HMAC.hexdigest('sha256', 'test_secret', expected_text)
      expect(@captured_request['ACCESS-SIGN']).to eq(expected_sign)
    end

    it 'sends and signs the absolute trading commission request target' do
      client = Bitflyer.http_private_client('test_key', 'test_secret')
      client.trading_commission(product_code: 'ETH_JPY')

      expected_path = '/v1/me/gettradingcommission?product_code=ETH_JPY'
      expected_sign = OpenSSL::HMAC.hexdigest('sha256', 'test_secret', "1000000GET#{expected_path}")
      expect(@captured_request).to have_attributes(method: 'GET', path: expected_path)
      expect(@captured_request['ACCESS-SIGN']).to eq(expected_sign)
    end

    it 'does not add auth headers without credentials' do
      connection_no_auth = described_class.new(nil, nil)
      connection_no_auth.get('/v1/gethealth')

      expect(@captured_request['ACCESS-KEY']).to be_nil
      expect(@captured_request['ACCESS-SIGN']).to be_nil
    end
  end

  describe 'sign_request (via post)' do
    let(:connection) { described_class.new('test_key', 'test_secret') }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: '{}') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start) do |_host, _port, **_opts|
        http = double('http')
        allow(http).to receive(:request) do |req|
          @captured_request = req
          http_response
        end
        http
      end
      allow(Time).to receive_message_chain(:now, :to_i).and_return(1_000_000)
    end

    it 'includes body in POST signature' do
      connection.post('/v1/me/sendchildorder', product_code: 'BTC_JPY')

      expected_text = '1000000POST/v1/me/sendchildorder{"product_code":"BTC_JPY"}'
      expected_sign = OpenSSL::HMAC.hexdigest('sha256', 'test_secret', expected_text)
      expect(@captured_request['ACCESS-SIGN']).to eq(expected_sign)
    end
  end
end
