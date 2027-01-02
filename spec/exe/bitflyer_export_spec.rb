# frozen_string_literal: true

require 'bitflyer/version'
require 'csv'
require 'json'
require 'open3'
require 'rbconfig'

describe 'exe/bitflyer-export' do
  let(:exe) { File.expand_path('../../exe/bitflyer-export', __dir__) }
  let(:credentials) { { 'BITFLYER_API_KEY' => 'key', 'BITFLYER_API_SECRET' => 'secret' } }
  let(:command_stub) do
    <<~'RUBY'
      require 'bitflyer'

      def Bitflyer.http_private_client(key, secret, **)
        abort 'Unexpected client creation' if ENV['EXPORT_TEST_NO_CLIENT']
        raise 'Incorrect credentials' unless [key, secret] == %w[key secret]

        stub = Object.new
        def stub.each_execution(**options)
          if options == { product_code: '=1+1' }
            return [{ 'child_order_id' => '+1+1', 'child_order_acceptance_id' => " \t@SUM(1,2)" }].each
          end

          expected = { product_code: 'BTC_JPY', count: 2, before: 100, after: 20, max_pages: 3 }
          raise 'Incorrect execution arguments' unless options == expected

          Enumerator.new do |rows|
            rows << { 'id' => 99, 'side' => 'BUY', 'price' => 10, 'size' => 0.5, 'commission' => 0,
                      'child_order_id' => "order,\"with quotes\"\nand a newline", 'extra' => 'ignored' }
            if ENV['EXPORT_TEST_FAILURE']
              raise Bitflyer::HTTP::ResponseError.new(503, 'private response body')
            end

            rows << { 'id' => 98, 'product_code' => 'ETH_JPY', 'side' => 'SELL' }
          end
        end

        def stub.each_balance_history(**options)
          case options
          when { currency_code: '+1+1' }
            [{ 'product_code' => "\tBTC_JPY", 'trade_type' => '＝1+1',
               'order_id' => " \r=1+1", 'balance' => '-1+1' }].each
          when { currency_code: 'JPY', max_pages: 0 }
            [].each
          when { currency_code: 'JPY', before: 30 }
            [{ 'id' => 29, 'trade_type' => 'SELL', 'amount' => -20.5, 'balance' => 50, 'order_id' => '' },
             { 'id' => 28, 'currency_code' => 'BTC', 'product_code' => 'BTC_JPY' }].each
          else
            raise 'Incorrect balance arguments'
          end
        end

        def stub.close; end

        stub
      end

      load ARGV.shift
    RUBY
  end

  def run_export(*args, env: credentials)
    Open3.capture3(env, RbConfig.ruby, '-e', command_stub, '--', exe, *args)
  end

  def run_export_page(page, *args)
    stub = <<~RUBY
      require 'bitflyer'

      class Bitflyer::HTTP::Connection
        def send_request(_request)
          Struct.new(:code, :body).new('200', ENV.fetch('EXPORT_TEST_PAGE'))
        end
      end

      load ARGV.shift
    RUBY
    env = credentials.merge('EXPORT_TEST_PAGE' => page)
    Open3.capture3(env, RbConfig.ruby, '-e', stub, '--', exe, *args, '--max-pages', '1')
  end

  def export_page(page, *args)
    stdout, stderr, status = run_export_page(page, *args)
    expect(status).to be_success, stderr
    CSV.parse(stdout, headers: true)
  end

  let(:history_page_stub) do
    <<~RUBY
      require 'bitflyer'

      def Bitflyer.http_private_client(key, secret, **)
        client = Bitflyer::HTTP::Private::Client.new(key, secret)
        def client.executions(before:, **)
          before == 42 ? JSON.parse(ENV.fetch('EXPORT_TEST_NEXT_PAGE')) : [{ 'id' => 42 }]
        end
        def client.balance_history(before:, **)
          return executions(before: before) if ENV.key?('EXPORT_TEST_NEXT_PAGE')

          ids = { 100 => [90, 95], 90 => [80] }.fetch(before, [])
          ids.map { |id| { 'id' => id } }
        end
        client
      end

      if ENV['EXPORT_TEST_WRITE_FAILURE']
        def $stdout.<<(line)
          raise Errno::ENOSPC if line.start_with?('95,')

          super
        end
      end

      load ARGV.shift
    RUBY
  end

  let(:execution_headers) do
    %w[id product_code exec_date side price size commission child_order_id child_order_acceptance_id]
  end

  let(:execution_args) do
    %w[executions --product-code BTC_JPY --count 2 --before 100 --after 20 --max-pages 3]
  end

  it 'streams execution rows in API order with stable columns and CSV escaping' do
    stdout, stderr, status = run_export(*execution_args)

    expect(status.exitstatus).to eq(0), stderr
    expect(stderr).to be_empty
    expected = [
      execution_headers,
      ['99', 'BTC_JPY', nil, 'BUY', '10', '0.5', '0', "order,\"with quotes\"\nand a newline", nil],
      ['98', 'BTC_JPY', nil, 'SELL', nil, nil, nil, nil, nil]
    ]
    expect(CSV.parse(stdout)).to eq(expected)
  end

  it 'exports balance history with a currency and resume cursor' do
    stdout, stderr, status = run_export('balance-history', '--currency-code', 'JPY', '--before', '30')

    expect(status.exitstatus).to eq(0), stderr
    expected = [
      %w[id currency_code trade_date event_date product_code trade_type price amount
         quantity commission balance order_id],
      ['29', 'JPY', nil, nil, nil, 'SELL', nil, '-20.5', nil, nil, '50', ''],
      ['28', 'JPY', nil, nil, 'BTC_JPY', nil, nil, nil, nil, nil, nil, nil]
    ]
    expect(CSV.parse(stdout)).to eq(expected)
  end

  it 'writes only the CSV header and keeps truncated JSON out of the error message' do
    page = '[{"id":42,"child_order_id":"private-order"},{"id":'
    stdout, stderr, status = run_export_page(page, 'executions', '--product-code', 'BTC_JPY')

    expect(status.exitstatus).to eq(1)
    expect(CSV.parse(stdout)).to eq([execution_headers])
    expect(stderr).to eq("bitflyer-export: Export failed (TypeError)\n")
  end

  it 'preserves execution decimals and escapes negative-looking text' do
    page = <<~JSON
      [{"id":2,"price":123456789.12345677,"size":0.5000,"commission":-0.00000001,"child_order_id":"-0.00000001"},
       {"id":1,"price":123456789.12345678}]
    JSON
    rows = export_page(page, 'executions', '--product-code', '=SUM(1,2)')

    expect(rows['product_code']).to eq(["'=SUM(1,2)", "'=SUM(1,2)"])
    expect(rows['price']).to eq(%w[123456789.12345677 123456789.12345678])
    expect(rows.first.values_at('size', 'commission', 'child_order_id')).to eq(
      ['0.5000', '-0.00000001', "'-0.00000001"]
    )
  end

  it 'preserves distinct balances and the original spelling of balance adjustments' do
    page = <<~JSON
      [{"id":2,"balance":123456789.12345677,"amount":-20.5000,"quantity":1.00E-08},
       {"id":1,"balance":123456789.12345678,"amount":-0.00000001}]
    JSON
    rows = export_page(page, 'balance-history', '--currency-code', '@JPY')

    expect(rows['currency_code']).to eq(["'@JPY", "'@JPY"])
    expect(rows['balance']).to eq(%w[123456789.12345677 123456789.12345678])
    expect(rows['amount']).to eq(%w[-20.5000 -0.00000001])
    expect(rows.first['quantity']).to eq('1.00E-08')
  end

  it 'escapes formula-like product codes and execution record fields as text' do
    stdout, stderr, status = run_export('executions', '--product-code==1+1')

    expect(status.exitstatus).to eq(0), stderr
    row = CSV.parse(stdout, headers: true).first
    expect(row.values_at('product_code', 'child_order_id', 'child_order_acceptance_id')).to eq(
      ["'=1+1", "'+1+1", "' \t@SUM(1,2)"]
    )
  end

  it 'escapes formula-like currency codes and balance record fields as text' do
    stdout, stderr, status = run_export('balance-history', '--currency-code=+1+1')

    expect(status.exitstatus).to eq(0), stderr
    row = CSV.parse(stdout, headers: true).first
    expect(row.values_at('currency_code', 'product_code', 'trade_type', 'order_id', 'balance')).to eq(
      ["'+1+1", "'\tBTC_JPY", "'＝1+1", "' \r=1+1", "'-1+1"]
    )
  end

  it 'writes the header when the page budget is zero' do
    stdout, stderr, status = run_export('balance-history', '--currency-code', 'JPY', '--max-pages', '0')

    expect(status.exitstatus).to eq(0), stderr
    expect(CSV.parse(stdout).length).to eq(1)
    expect(stdout).to start_with('id,currency_code,')
  end

  it 'leaves completed rows on stdout and reports an HTTP failure on stderr' do
    stdout, stderr, status = run_export(*execution_args, env: credentials.merge('EXPORT_TEST_FAILURE' => '1'))

    expect(status.exitstatus).to eq(1)
    expect(CSV.parse(stdout, headers: true).map { |row| row['id'] }).to eq(['99'])
    expect(stderr).to eq("bitflyer-export: bitFlyer API returned HTTP 503\n")
  end

  it 'recovers an out-of-order page by replaying from the confirmed cursor' do
    command = [RbConfig.ruby, '-e', history_page_stub, '--', exe,
               'balance-history', '--currency-code', 'JPY', '--count', '2', '--max-pages', '1']
    failing_env = credentials.merge('EXPORT_TEST_WRITE_FAILURE' => '1')
    partial_csv, stderr, status = Open3.capture3(failing_env, *command, '--before', '100')

    expect(status.exitstatus).to eq(1)
    expect(stderr).to include('Errno::ENOSPC')
    imported = CSV.parse(partial_csv, headers: true).map { |row| row['id'] }
    expect(imported).to eq(['90'])

    replayed_csv, stderr, status = Open3.capture3(credentials, *command, '--before', '100')

    expect(status).to be_success, stderr
    replayed = CSV.parse(replayed_csv, headers: true).map { |row| row['id'] }
    expect(replayed).to eq(%w[90 95])
    expect(imported + (replayed - imported)).to eq(%w[90 95])
  end

  { '[{"id":41},{"id":42}]' => [1, "bitflyer-export: bitFlyer history ID must be less than the before cursor\n"],
    '[{"id":41},{"id":20}]' => [1, "bitflyer-export: bitFlyer history ID must be greater than the after bound\n"],
    '[]' => [0, ''], '{}' => [1, "bitflyer-export: Export failed (TypeError)\n"],
    '""' => [1, "bitflyer-export: Export failed (TypeError)\n"] }.each do |page, (exit_code, diagnostic)|
    it "exits #{exit_code} when the next history page is #{page}" do
      env = credentials.merge('EXPORT_TEST_NEXT_PAGE' => page)
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-e', history_page_stub, '--', exe, *execution_args)

      expect(status.exitstatus).to eq(exit_code), stderr
      expect(CSV.parse(stdout, headers: true).map { |row| row['id'] }).to eq(['42'])
      expect(stderr).to eq(diagnostic)
    end
  end

  ['41', false, true, 40.5].each do |id|
    it "fails the export when the next page has ID #{id.inspect}" do
      env = credentials.merge('EXPORT_TEST_NEXT_PAGE' => JSON.generate([{ id: id }]))
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-e', history_page_stub, '--', exe, *execution_args)

      expect(status.exitstatus).to eq(1)
      expect(CSV.parse(stdout, headers: true).map { |row| row['id'] }).to eq(['42'])
      expect(stderr).to eq("bitflyer-export: Expected a bitFlyer history ID to be an Integer, got #{id.class}\n")
    end
  end

  [
    %w[executions --product-code BTC_JPY],
    %w[balance-history --currency-code JPY]
  ].each do |args|
    {
      'bitFlyer history page contains a missing ID' => {},
      'bitFlyer history page contains a null ID' => { id: nil },
      'Expected a bitFlyer history record to be a Hash, got NilClass' => nil
    }.each do |diagnostic, record|
      it "reports #{diagnostic.inspect} in #{args.first} and keeps only rows from completed pages" do
        env = credentials.merge('EXPORT_TEST_NEXT_PAGE' => JSON.generate([{ id: 41 }, record]))
        stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, '-e', history_page_stub, '--', exe, *args)

        expect(status.exitstatus).to eq(1)
        expect(CSV.parse(stdout, headers: true).map { |row| row.values_at('id', 'price') }).to eq([['42', nil]])
        expect(stderr).to eq("bitflyer-export: #{diagnostic}\n")
      end
    end
  end

  [
    %w[unknown],
    %w[--version=CSV],
    %w[--version=foo],
    %w[executions --version=CSV],
    %w[executions --version=foo],
    %w[balance-history --version=CSV],
    %w[balance-history --version=foo],
    %w[executions],
    %w[executions --currency-code JPY],
    %w[executions --product-code BTC_JPY --count 0],
    %w[executions --product-code BTC_JPY --before 3.5],
    %w[executions --product-code BTC_JPY --max-pages -1],
    %w[executions --product-code BTC_JPY extra]
  ].each do |args|
    it "rejects invalid arguments (#{args.join(' ')}) before creating the client" do
      stdout, stderr, status = run_export(*args, env: credentials.merge('EXPORT_TEST_NO_CLIENT' => '1'))

      expect(status.exitstatus).to eq(2)
      expect(stdout).to be_empty
      expect(stderr).to include('Run bitflyer-export --help for usage.')
    end
  end

  [
    ['executions', '--product-code', "\u3000--count", '--max-pages', '0'],
    ['balance-history', '--currency-code', "\u00A0-h", '--max-pages', '0'],
    %w[executions --product-code --max-pages],
    %w[balance-history --currency-code --count],
    %w[executions --product-code=-h],
    %w[balance-history --currency-code --count --currency-code JPY]
  ].each do |dataset, code_argument, *rest|
    it "rejects a flag-like code (#{[dataset, code_argument, *rest].join(' ')}) before creating the client" do
      stdout, stderr, status = run_export(dataset, code_argument, *rest,
                                          env: credentials.merge('EXPORT_TEST_NO_CLIENT' => '1'))

      expect(status.exitstatus).to eq(2), stderr
      expect(stdout).to be_empty
      expect(stderr).to include("invalid argument: #{code_argument.split('=').first}")
    end
  end

  [%w[executions --product-code], %w[balance-history --currency-code]].each do |dataset, option|
    it "rejects a blank #{option} containing Unicode whitespace before creating the client" do
      env = credentials.merge('EXPORT_TEST_NO_CLIENT' => '1')
      stdout, stderr, status = run_export(dataset, option, " \u3000\u00A0", '--max-pages', '0', env: env)

      expect(status.exitstatus).to eq(2), stderr
      expect(stdout).to be_empty
      expect(stderr).to include("missing argument: #{option}")
    end
  end

  %w[BITFLYER_API_KEY BITFLYER_API_SECRET].each do |variable|
    values = { 'missing' => nil, 'empty' => '', 'whitespace-only' => " \t\n", 'Unicode whitespace' => "\u3000\u00A0" }
    values.each do |kind, value|
      it "rejects #{kind} values for #{variable} before creating the client" do
        env = credentials.merge(variable => value, 'EXPORT_TEST_NO_CLIENT' => '1')
        stdout, stderr, status = run_export(*execution_args, env: env)

        expect(status.exitstatus).to eq(2), stderr
        expect(stdout).to be_empty
        expect(stderr).to include('Set BITFLYER_API_KEY and BITFLYER_API_SECRET')
      end
    end
  end

  [%w[--version], %w[executions --version], %w[balance-history --version]].each do |args|
    it "prints the gem version without credentials or a client (#{args.join(' ')})" do
      env = credentials.transform_values { nil }.merge('EXPORT_TEST_NO_CLIENT' => '1')
      stdout, stderr, status = run_export(*args, env: env)

      expect(status.exitstatus).to eq(0), stderr
      expect(stdout).to eq("bitflyer-export #{Bitflyer::VERSION}\n")
      expect(stderr).to be_empty
    end
  end

  %w[-h --help].each do |flag|
    it "shows both usages without credentials (#{flag})" do
      stdout, stderr, status = run_export(flag, env: credentials.transform_values { nil })

      expect(status.exitstatus).to eq(0), stderr
      expect(stdout).to include('bitflyer-export executions --product-code CODE [options]',
                                'bitflyer-export balance-history --currency-code CODE [options]',
                                '--before', '--max-pages')
      expect(stderr).to be_empty
    end

    [
      %w[executions --product-code --currency-code],
      %w[balance-history --currency-code --product-code]
    ].each do |dataset, supported, unsupported|
      it "shows only supported options without credentials (#{dataset} #{flag})" do
        stdout, stderr, status = run_export(dataset, flag, env: credentials.transform_values { nil })

        expect(status.exitstatus).to eq(0), stderr
        expect(stdout).to start_with("Usage: bitflyer-export #{dataset} #{supported} CODE [options]\n")
        expect(stdout).to include('--count', '--before', '--after', '--max-pages')
        expect(stdout).not_to include(unsupported)
        expect(stderr).to be_empty
      end
    end
  end
end
