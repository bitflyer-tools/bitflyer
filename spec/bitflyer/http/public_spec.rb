# frozen_string_literal: true

require 'spec_helper'

describe Bitflyer::HTTP::Public::Client do
  let(:client) { described_class.new }
  let(:connection) { instance_double(Bitflyer::HTTP::Connection) }
  let(:response) { double('Response', body: {}) }

  before do
    allow(Bitflyer::HTTP::Connection).to receive(:new).with(nil, nil).and_return(connection)
    allow(connection).to receive(:get).and_return(response)
  end

  describe '#markets' do
    it 'calls GET /v1/markets' do
      client.markets
      expect(connection).to have_received(:get).with('/v1/markets')
    end
  end

  describe '#board' do
    it 'calls GET /v1/board with default product_code' do
      client.board
      expect(connection).to have_received(:get).with('/v1/board', product_code: 'BTC_JPY')
    end

    it 'calls GET /v1/board with custom product_code' do
      client.board(product_code: 'ETH_JPY')
      expect(connection).to have_received(:get).with('/v1/board', product_code: 'ETH_JPY')
    end
  end

  describe '#ticker' do
    it 'calls GET /v1/ticker with default product_code' do
      client.ticker
      expect(connection).to have_received(:get).with('/v1/ticker', product_code: 'BTC_JPY')
    end
  end

  describe '#board_state' do
    it 'calls GET /v1/getboardstate with default product_code' do
      client.board_state
      expect(connection).to have_received(:get).with('/v1/getboardstate', product_code: 'BTC_JPY')
    end

    it 'calls GET /v1/getboardstate with custom product_code' do
      client.board_state(product_code: 'ETH_JPY')
      expect(connection).to have_received(:get).with('/v1/getboardstate', product_code: 'ETH_JPY')
    end
  end

  describe '#executions' do
    it 'calls GET /v1/executions with default params' do
      client.executions
      expect(connection).to have_received(:get).with(
        '/v1/executions', product_code: 'BTC_JPY', count: nil, before: nil, after: nil
      )
    end

    it 'passes optional parameters' do
      client.executions(product_code: 'ETH_JPY', count: 10, before: 100, after: 50)
      expect(connection).to have_received(:get).with(
        '/v1/executions',
        product_code: 'ETH_JPY', count: 10, before: 100, after: 50
      )
    end
  end

  describe '#each_execution' do
    let(:latest_page_params) { { product_code: 'BTC_JPY', count: nil, before: nil, after: nil } }

    def execution_page(*ids)
      Bitflyer::HTTP::Response.new(ids.map { |id| { 'id' => id } })
    end

    it 'fetches pages lazily using the lowest ID and preserves filters and response order' do
      filters = { product_code: 'ETH_JPY', count: 3, after: 10 }
      history = client.each_execution(**filters, before: 100)
      expect(connection).not_to have_received(:get)

      expect(connection).to receive(:get).with('/v1/executions', filters.merge(before: 100))
                                         .ordered.and_return(execution_page(95, 90, 92))
      expect(connection).to receive(:get).with('/v1/executions', filters.merge(before: 90))
                                         .ordered.and_return(execution_page(80))
      expect(connection).to receive(:get).with('/v1/executions', filters.merge(before: 80))
                                         .ordered.and_return(execution_page)

      expect(history.map { |execution| execution.fetch('id') }).to eq([95, 90, 92, 80])
    end

    it 'uses the numeric minimum across digit boundaries' do
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                         .ordered.and_return(execution_page(10, 9, 11))
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params.merge(before: 9))
                                         .ordered.and_return(execution_page(8))

      expect(client.each_execution(max_pages: 2).map { |entry| entry.fetch('id') }).to eq([10, 9, 11, 8])
    end

    it 'skips requests when no integer ID fits between the exclusive bounds' do
      [101, 100, 99].each do |before|
        expect(client.each_execution(before: before, after: 100).to_a).to be_empty
      end

      expect(connection).not_to have_received(:get)
    end

    it 'yields the entire page without fetching again when its lowest ID is just above after' do
      expect(connection).to receive(:get).once.and_return(execution_page(101, 102))

      expect(client.each_execution(before: 103, after: 100).to_a).to eq([{ 'id' => 101 }, { 'id' => 102 }])
    end

    it 'replays an interrupted page and resumes from its minimum ID without skipping executions' do
      options = { count: 3, max_pages: 1 }
      params = latest_page_params.merge(count: 3)
      expect(connection).to receive(:get).with('/v1/executions', params.merge(before: 100))
                                         .twice.ordered.and_return(execution_page(95, 90, 92))
      expect(connection).to receive(:get).with('/v1/executions', params.merge(before: 90))
                                         .ordered.and_return(execution_page(80))

      processed_ids = client.each_execution(**options, before: 100).take(2).map { |entry| entry.fetch('id') }
      expect(processed_ids).to eq([95, 90])

      replayed_ids = client.each_execution(**options, before: 100).map { |entry| entry.fetch('id') }
      processed_ids |= replayed_ids
      expect(processed_ids).to eq([95, 90, 92])

      older_entries = client.each_execution(**options, before: replayed_ids.min).to_a
      expect(older_entries).to eq([{ 'id' => 80 }])
    end

    it 'starts at the latest page and stops fetching when the caller has enough records' do
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                         .once.and_return(execution_page(95, 90))

      expect(client.each_execution.first).to eq('id' => 95)
    end

    it 'stops at the requested page budget' do
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                         .once.and_return(execution_page(95, 90))

      expect(client.each_execution(max_pages: 1).to_a.size).to eq(2)
    end

    it 'allows a GET retry within a one-page budget' do
      transport = instance_double(Net::HTTP, finish: nil)
      page = instance_double(Net::HTTPOK, code: '200', body: '[{"id":42}]')
      request = have_attributes(method: 'GET', path: '/v1/executions?product_code=BTC_JPY')
      allow(Bitflyer::HTTP::Connection).to receive(:new).with(nil, nil).and_call_original
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(transport)
      expect(transport).to receive(:request).with(request).ordered.and_raise(EOFError)
      expect(transport).to receive(:request).with(request).ordered.and_return(page)

      expect(client.each_execution(max_pages: 1).to_a).to eq([{ 'id' => 42 }])
    end

    it 'defaults to a budget of ten page fetches' do
      id = 100
      expect(connection).to receive(:get).exactly(10).times { execution_page(id -= 1) }

      expect(client.each_execution.to_a.size).to eq(10)
    end

    it 'returns no executions and makes no requests with a zero page budget' do
      expect(client.each_execution(max_pages: 0).to_a).to be_empty
      expect(connection).not_to have_received(:get)
    end

    it 'rejects invalid page budgets before making a request' do
      [-1, 1.5, nil].each do |budget|
        expect { client.each_execution(max_pages: budget) }.to raise_error(ArgumentError, /max_pages/)
      end
      expect(connection).not_to have_received(:get)
    end

    it 'stops before yielding a page whose cursor does not move backward' do
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                         .ordered.and_return(execution_page(95, 90))
      expect(connection).to receive(:get).with('/v1/executions', latest_page_params.merge(before: 90))
                                         .ordered.and_return(execution_page(95, 90))

      expect(client.each_execution.to_a).to eq([{ 'id' => 95 }, { 'id' => 90 }])
    end

    it 'propagates a request failure during iteration' do
      error = Bitflyer::HTTP::ResponseError.new(429, 'Rate limit exceeded')
      expect(connection).to receive(:get).and_raise(error)

      expect { client.each_execution.to_a }.to raise_error { |raised| expect(raised).to equal(error) }
    end

    [{}, ''].each do |body|
      it "rejects #{body.inspect} as a history page" do
        expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                           .and_return(Bitflyer::HTTP::Response.new(body))

        expect { client.each_execution.to_a }.to raise_error(TypeError, /Array, got #{body.class}/)
      end
    end

    ['9', false, true, 9.5].each do |id|
      it "rejects #{id.inspect} before yielding any rows from the page" do
        expect(connection).to receive(:get).and_return(execution_page(10, id))

        yielded = []
        expect { client.each_execution(max_pages: 1) { |entry| yielded << entry } }
          .to raise_error(Bitflyer::HTTP::InvalidHistoryIdError, /history ID to be an Integer, got #{id.class}/)
        expect(yielded).to be_empty
      end
    end

    [[{ 'id' => nil }], [{ 'id' => 42 }, { 'id' => nil }]].each do |page|
      it "rejects a null ID before yielding any of the page's #{page.size} rows" do
        expect(connection).to receive(:get).with('/v1/executions', latest_page_params)
                                           .and_return(Bitflyer::HTTP::Response.new(page))

        yielded = []
        expect { client.each_execution { |entry| yielded << entry } }
          .to raise_error(Bitflyer::HTTP::NullHistoryIdError, /history page contains a null ID/)
        expect(yielded).to be_empty
      end
    end
  end

  describe '#chats' do
    it 'formats a Time from_date as ISO 8601 with milliseconds' do
      frozen_time = Time.new(2025, 1, 10, 0, 0, 0, '+00:00')
      client.chats(from_date: frozen_time)
      expect(connection).to have_received(:get).with('/v1/getchats', from_date: '2025-01-10T00:00:00.000')
    end

    it 'passes a String from_date through unchanged' do
      from_date = '2025-01-10T09:00:00.123+09:00'
      client.chats(from_date: from_date)
      expect(connection).to have_received(:get).with('/v1/getchats', from_date: from_date)
    end
  end
end

describe 'Public HTTP requests' do
  let(:client) { Bitflyer.http_public_client }

  describe 'explicit nil query arguments' do
    let(:http) { instance_double(Net::HTTP) }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: '[]') }

    before do
      allow(Net::HTTP).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(http_response)
    end

    {
      board: '/v1/board',
      ticker: '/v1/ticker',
      board_state: '/v1/getboardstate',
      executions: '/v1/executions'
    }.each do |method, path|
      it "omits a nil product_code from #{method}" do
        client.public_send(method, product_code: nil)
        expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: path))
      end
    end

    it 'omits a nil product_code when consuming the execution enumerator' do
      expect(client.each_execution(product_code: nil).to_a).to be_empty
      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/executions'))
    end

    it 'omits a nil product_code when iterating over executions with a block' do
      client.each_execution(product_code: nil) { |execution| raise "Unexpected execution: #{execution}" }
      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/executions'))
    end

    it 'omits a nil from_date from chats' do
      client.chats(from_date: nil)
      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/getchats'))
    end
  end

  describe 'GET /v1/gethealth' do
    let(:http) { instance_double(Net::HTTP) }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: '{"status":"NORMAL"}') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(http_response)
    end

    it 'calls GET /v1/gethealth' do
      client.health
      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/gethealth'))
    end

    it 'calls GET /v1/gethealth with the requested product code' do
      client.health(product_code: 'ETH_JPY')
      expect(http).to have_received(:request).with(
        have_attributes(method: 'GET', path: '/v1/gethealth?product_code=ETH_JPY')
      )
    end

    it 'calls GET /v1/gethealth when product_code is explicitly nil' do
      client.health(product_code: nil)
      expect(http).to have_received(:request).with(have_attributes(method: 'GET', path: '/v1/gethealth'))
    end
  end

  describe 'GET /v1/getchats' do
    let(:http) { instance_double(Net::HTTP) }
    let(:http_response) { instance_double(Net::HTTPOK, code: '200', body: '[]') }

    before do
      allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_return(http)
      allow(http).to receive(:request).and_return(http_response)
    end

    it 'encodes the same UTC cutoff for equivalent times with different offsets' do
      instant = Time.utc(2025, 1, 10, 0, 0, 0, 123_000)
      client.chats(from_date: instant)
      client.chats(from_date: instant.getlocal('+09:00').freeze)
      expect(http).to have_received(:request).with(
        have_attributes(method: 'GET', path: '/v1/getchats?from_date=2025-01-10T00%3A00%3A00.123')
      ).twice
    end

    it 'encodes the default cutoff five days before the current instant in UTC' do
      instant = Time.utc(2025, 1, 15, 0, 0, 0, 123_000)
      allow(Time).to receive(:now).and_return(instant.getlocal('+00:00'), instant.getlocal('+09:00'))

      2.times { client.chats }
      expect(http).to have_received(:request).with(
        have_attributes(method: 'GET', path: '/v1/getchats?from_date=2025-01-10T00%3A00%3A00.123')
      ).twice
    end
  end
end
