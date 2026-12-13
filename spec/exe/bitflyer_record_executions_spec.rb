# frozen_string_literal: true

require 'bitflyer'
require 'io/wait'
require 'json'
require 'open3'
require 'rbconfig'
require 'timeout'

describe 'exe/bitflyer-record-executions' do
  let(:exe) { File.expand_path('../../exe/bitflyer-record-executions', __dir__) }
  let(:executions) do
    [
      { 'id' => 1, 'exec_date' => '2025-01-01T00:00:00.001', 'price' => 100, 'size' => 0.25, 'side' => 'BUY' },
      { 'id' => 2, 'exec_date' => '2025-01-01T00:00:01.002', 'price' => 110, 'size' => 0.75, 'side' => 'SELL' }
    ]
  end

  let(:stub_client) do
    <<~RUBY
      require 'bitflyer'
      require 'io/nonblock'

      class StubClient
        attr_accessor :disconnected, :subscription_failed

        def subscribe(channel, &callback)
          raise "Unexpected channel" unless channel == :lightning_executions_BTC_JPY

          @channel = channel
          @callback = callback
        end

        def ready=(callback)
          Thread.new do
            STDIN.gets
            callback.call
            if ENV['REJECT_SUBSCRIPTION']
              subscription_failed.call(@channel, 'invalid channel')
            else
              @callback.call(execution_batch)
              disconnected.call(EOFError.new('connection lost'))
              callback.call
            end
          end
        end

        def shutdown
          warn 'Stub client shut down' unless ENV['BLOCK_STDERR_AT']
        end

        private

        def execution_batch
          return [{ 'payload' => 'x' * (2 * 1024 * 1024) }] if ENV['BLOCK_STDOUT']

          #{executions.inspect}
        end
      end

      def Bitflyer.realtime_client
        StubClient.new
      end

      if (blocked_diagnostic = ENV['BLOCK_STDERR_AT'])
        TracePoint.trace(:call) do |event|
          next unless event.method_id == :log && event.defined_class == ExecutionRecorder
          next unless event.binding.local_variable_get(:message).start_with?(blocked_diagnostic)

          event.disable
          STDERR.nonblock do
            ['x' * 4096, 'x'].each do |padding|
              loop do
                break if STDERR.write_nonblock(padding, exception: false) == :wait_writable
              end
            end
          end
          STDOUT.syswrite("Stderr pipe full\\n")
        end
      end

      load ARGV.shift
    RUBY
  end

  def run_recorder(env: {}, arguments: ['BTC_JPY'], &block)
    Open3.popen3(env, RbConfig.ruby, '-e', stub_client, '--', exe, *arguments) do |input, output, error, process|
      Timeout.timeout(10) { block.call(input, output, error, process) }
    ensure
      Process.kill('KILL', process.pid) if process.alive?
    end
  end

  %w[INT TERM].each do |signal|
    { 'startup' => 'Connecting', 'reconnect' => 'Disconnected' }.each do |phase, diagnostic|
      it "shuts down on SIG#{signal} with a full stderr pipe at #{phase}" do
        run_recorder(env: { 'BLOCK_STDERR_AT' => diagnostic }) do |input, output, _error, process|
          input.puts
          expect(output.each_line.find { |line| line == "Stderr pipe full\n" }).to eq("Stderr pipe full\n")

          Process.kill(signal, process.pid)
          expect(process.join(2)).not_to be_nil, 'Recorder did not exit within 2 seconds'
          expect(process.value).to be_success
        end
      end
    end

    it "preserves the batch and shuts down on SIG#{signal}" do
      run_recorder do |input, output, error, process|
        input.puts
        records = 2.times.map { JSON.parse(output.gets) }
        expect(records).to eq(executions)
        expect(Bitflyer::MarketData.ohlcv(records, interval: 60)).to contain_exactly(
          start: Time.utc(2025), open: 100, high: 110, low: 100, close: 110, volume: 1.0
        )

        diagnostics = 4.times.map { error.gets }
        expect(diagnostics).to match([
          /\A\S+Z Connecting for lightning_executions_BTC_JPY/,
          /\A\S+Z Connection ready/,
          /\A\S+Z Disconnected \(possible data gap\): connection lost/,
          /\A\S+Z Connection ready/
        ])
        Process.kill(signal, process.pid)
        expect(process.value).to be_success
        expect(output.read).to be_empty
        expect(error.read).to eq("Stub client shut down\n")
      end
    end

    it "shuts down on SIG#{signal} while the stdout pipe stays open and unread" do
      run_recorder(env: { 'BLOCK_STDOUT' => '1' }) do |input, output, error, process|
        input.puts
        output.wait_readable

        Process.kill(signal, process.pid)
        expect(process.value).to be_success
        expect(error.read).to include('Stub client shut down')
      end
    end
  end

  it 'reports a broken stdout pipe and exits unsuccessfully' do
    run_recorder do |input, output, error, process|
      output.close
      input.puts

      expect(error.read).to include('Recording failed (Errno::EPIPE)', 'Stub client shut down')
      expect(process.value.exitstatus).to eq(1)
    end
  end

  it 'reports a subscription rejection without writing to stdout' do
    run_recorder(env: { 'REJECT_SUBSCRIPTION' => '1' }) do |input, output, error, process|
      input.puts

      expect(output.read).to be_empty
      expect(error.read).to include('Subscription failed for lightning_executions_BTC_JPY', 'invalid channel')
      expect(process.value.exitstatus).to eq(1)
    end
  end

  it 'rejects invalid arguments before making a connection' do
    run_recorder(arguments: %w[BTC_JPY ETH_JPY]) do |input, output, error, process|
      input.close
      expect(output.read).to be_empty
      expect(error.read).to eq("Usage: bitflyer-record-executions PRODUCT_CODE\n")
      expect(process.value.exitstatus).to eq(1)
    end
  end
end
