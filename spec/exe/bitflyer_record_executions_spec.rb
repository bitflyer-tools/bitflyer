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
  let(:large_batch) { Array.new(1000) { |id| { 'id' => id, 'payload' => 'x' * 11 } } }

  let(:expected_channel) do
    Bitflyer::Realtime::PUBLIC_CHANNEL_NAMES.find do |name|
      Bitflyer::Realtime.channel_setter_name(name) == 'executions_btc_jpy='
    end
  end

  let(:stub_client) do
    <<~RUBY
      require 'bitflyer'
      require 'io/nonblock'

      if ENV['BLOCK_STDOUT']
        STDOUT_BLOCKED = Queue.new

        def STDOUT.wait_writable(...)
          unless @reported_wait
            @reported_wait = true
            STDOUT_BLOCKED << true
          end
          super
        end
      end

      if ENV['CALLBACK_OVERFLOW'] || ENV['STOP_ON_OVERFLOW']
        def STDERR.write_nonblock(message, ...)
          return super unless message.include?(' queue overflow')

          warn 'Overflow write attempted' if ENV['STOP_ON_OVERFLOW']
          @attempts = @attempts.to_i + 1
          if @attempts == 1
            Process.kill('TERM', Process.pid) if ENV['STOP_ON_OVERFLOW']
            return :wait_writable
          end
          return :wait_writable if ENV['STOP_ON_OVERFLOW'] == 'blocked'

          super
        end
      end

      if ENV['COUNT_STDOUT_WRITES']
        STDOUT.sync = true

        def STDOUT.chunk_sizes
          @chunk_sizes ||= []
        end

        def STDOUT.write_nonblock(chunk, exception:)
          raise 'Expected complete NDJSON lines' unless chunk.end_with?("\\n")

          chunk_sizes << chunk.bytesize
          write(chunk)
        end
      end

      if ENV['PARTIAL_STDOUT_WRITE']
        STDOUT.sync = true

        def STDOUT.write_nonblock(chunk, exception:)
          @attempts = @attempts.to_i + 1
          case @attempts
          when 1 then write(chunk.byteslice(0, chunk.index('雪') + 1))
          when 2 then :wait_writable
          else write(chunk)
          end
        end
      end

      class StubClient
        attr_accessor :disconnected, :subscription_failed

        def take_callback_overflow
          ENV['CALLBACK_OVERFLOW'] && STDOUT_BLOCKED.pop(timeout: 0)
        end

        def subscribe(channel, &callback)
          raise "Unexpected channel" unless channel == #{expected_channel.to_sym.inspect}

          @channel = channel
          @callback = callback
        end

        def ready=(callback)
          Thread.new do
            STDIN.gets
            callback.call
            if ENV['REJECT_ON_RECONNECT']
              reject_on_reconnect
            elsif ENV['FILL_QUEUE']
              fill_queue
              @callback.call(ENV['MALFORMED'] ? [nil] : [{ 'id' => 'rejected' }])
              STDIN.gets
              @callback.call([{ 'id' => 'resumed' }])
            elsif ENV['OUTPUT_OVERFLOW']
              @callback.call(execution_batch)
              STDOUT_BLOCKED.pop
              4.times { |id| @callback.call([{ 'id' => id }, *execution_batch]) }
              @callback.call([{ 'id' => 4 }])
            elsif ENV['DISCONNECT_ON_WAIT']
              Thread.new { @callback.call(execution_batch) }
              STDOUT_BLOCKED.pop
              disconnected.call(EOFError.new('connection lost'))
            else
              @callback.call(execution_batch)
              next if ENV['CALLBACK_OVERFLOW']

              disconnected.call(EOFError.new('connection lost'))
              callback.call
              STDIN.gets # Keep the simulated connection alive until shutdown.
            end
          end
        end

        def shutdown
          warn JSON.generate(STDOUT.chunk_sizes) if ENV['COUNT_STDOUT_WRITES']
          warn 'Stub client shut down' unless ENV['BLOCK_STDERR_AT']
        end

        private

        def fill_queue
          @callback.call(execution_batch)
          STDOUT_BLOCKED.pop
          if ENV['FILL_QUEUE'] == 'bytes'
            overhead = JSON.generate('payload' => '').bytesize + 1
            @callback.call([{ 'payload' => 'x' * (8 * 1024 * 1024 - overhead) }])
          else
            1024.times { |id| @callback.call([{ 'id' => id }]) }
          end

          JSON.singleton_class.prepend(Module.new do
            def generate(record, ...)
              raise 'Unexpected encoding while full' if record['id'] == 'rejected'

              super
            end
          end)
        end

        def reject_on_reconnect
          lock = Mutex.new
          dispatcher = Bitflyer::Realtime::CallbackDispatcher.new(lock) { @callback }
          transport = Struct.new(:closed?)
          socket = transport.new(false)
          lock.synchronize { dispatcher.reset(socket) }
          dispatcher.enqueue_callback(@channel, 1, execution_batch, socket)
          STDOUT_BLOCKED.pop
          replacement = transport.new(false)
          lock.synchronize { dispatcher.reset(replacement) }
          dispatcher.enqueue_failure(replacement, @channel, 'invalid channel') do
            subscription_failed.call(@channel, 'invalid channel')
          end
        end

        def execution_batch
          return [{ 'payload' => 'x' * (2 * 1024 * 1024) }] if ENV['BLOCK_STDOUT']
          return #{large_batch.inspect} if ENV['COUNT_STDOUT_WRITES']
          return [{ 'payload' => '雪' }, { 'id' => 2 }] if ENV['PARTIAL_STDOUT_WRITE']

          #{executions.inspect}
        end
      end

      def Bitflyer.realtime_client(**)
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

  describe 'recording a raw Socket.IO event' do
    let(:stub_client) do
      <<~RUBY
        require 'bitflyer'

        class Bitflyer::Realtime::Transport
          def connect(url) = nil
          def closed? = false
          def close_for_shutdown = nil
        end

        class Bitflyer::Realtime::Client
          def ready=(_callback)
            websocket_client.emit_message(json: STDIN.gets)
            Process.kill('TERM', Process.pid) if ENV['STOP_AFTER_EVENT']
          end
        end

        load ARGV.shift
      RUBY
    end

    it 'reports an oversized batch dropped immediately before the first poll' do
      run_recorder(env: { 'STOP_AFTER_EVENT' => '1' }) do |input, _output, error, process|
        input.puts JSON.generate(['lightning_executions_BTC_JPY', [{ payload: 'x' * (8 * 1024 * 1024) }]])
        expect(process.value).to be_success
        expect(error.read.lines.grep(/Callback queue overflow/)).to contain_exactly(
          include('possible data gap')
        )
      end
    end

    it 'preserves decimal tokens and escaped strings byte for byte in arrival order' do
      run_recorder do |input, output, _error, process|
        records = [
          '{"id":2,"price":123456789.12345677,"size":0.123456789012345678,"payload":"a\n\"b\""}',
          '{"id":1,"price":123456789.12345678,"size":0.1234567890123456790}',
          '{"id":3,"price":1.2300E+07,"size":4.5678901234567890123e-10}'
        ]
        input.puts %(["lightning_executions_BTC_JPY",[#{records.join(',')}]])
        records.each { |record| expect(output.readline).to eq("#{record}\n") }
        Process.kill('TERM', process.pid)
        expect(process.value).to be_success
        expect(output.read).to be_empty
      end
    end
  end

  context 'with a product outside the generated catalog' do
    let(:expected_channel) { 'lightning_executions_NEW_JPY' }

    it 'records executions on the requested channel' do
      run_recorder(arguments: ['NEW_JPY']) do |input, output, _error, process|
        input.puts
        expect(JSON.parse(output.gets)).to eq(executions.first)
        Process.kill('TERM', process.pid)
        expect(process.value).to be_success
      end
    end
  end

  describe 'an idle output writer' do
    let(:stub_client) do
      <<~RUBY
        require 'weakref'

        module TrackOutput
          def run
            enqueue_output([{ 'id' => 1 }])
            writer = Thread.new { drain_output }
            Thread.pass until @output.num_waiting == 1
            GC.start
            abort 'Completed chunk still reachable' if @chunk.weakref_alive?
          ensure
            @output.close
            writer&.value
          end

          def write_chunk(chunk)
            @chunk = WeakRef.new(chunk)
          end
        end

        class ExecutionRecorder
          prepend TrackOutput
        end

        load ARGV.shift
      RUBY
    end

    it 'releases the completed chunk before another batch arrives' do
      run_recorder do |_input, _output, error, process|
        expect(process.value).to be_success, error.read
      end
    end
  end

  it 'writes 1000 executions in at most three bounded chunks' do
    run_recorder(env: { 'COUNT_STDOUT_WRITES' => '1' }) do |input, output, error, process|
      input.puts
      expected = large_batch.map { |execution| "#{JSON.generate(execution)}\n" }.join
      expect(output.read(expected.bytesize)).to eq(expected)

      Process.kill('TERM', process.pid)
      expect(process.value).to be_success
      sizes = JSON.parse(error.each_line.find { |line| line.start_with?('[') })
      expect(sizes.size).to be <= 3
      expect(sizes).to all(be <= 16 * 1024)
      expect(sizes.sum).to eq(expected.bytesize)
      expect(output.read).to be_empty
    end
  end

  it 'preserves the bytes after a partial write and a wait for stdout' do
    run_recorder(env: { 'PARTIAL_STDOUT_WRITE' => '1' }) do |input, output, _error, process|
      input.puts
      expect(output.gets).to eq("{\"payload\":\"雪\"}\n")
      expect(output.gets).to eq("{\"id\":2}\n")
      Process.kill('TERM', process.pid)
      expect(process.value).to be_success
      expect(output.read).to be_empty
    end
  end

  it 'exits on subscription rejection after reconnect while stdout remains full' do
    env = { 'BLOCK_STDOUT' => '1', 'REJECT_ON_RECONNECT' => '1' }
    run_recorder(env:) do |input, output, error, process|
      input.puts
      expect(output.wait_readable(2)).not_to be_nil
      expect(process.join(2)).not_to be_nil
      expect(process.value.exitstatus).to eq(1)
      expect(error.read).to include('Subscription failed for lightning_executions_BTC_JPY', 'invalid channel')
    end
  end

  it 'validates malformed batches even when the output queue is full' do
    env = { 'BLOCK_STDOUT' => '1', 'FILL_QUEUE' => 'batches', 'MALFORMED' => '1' }
    run_recorder(env:) do |input, _output, error, process|
      input.puts
      expect(error.read).to include('Recording failed (ArgumentError): Expected an array of execution objects')
      expect(process.value.exitstatus).to eq(1)
    end
  end

  %w[batches bytes].each do |limit|
    it "skips encoding at the pending #{limit} limit and resumes in FIFO order" do
      run_recorder(env: { 'BLOCK_STDOUT' => '1', 'FILL_QUEUE' => limit }) do |input, output, error, process|
        input.puts
        expect(3.times.map { error.gets }.last).to include('Output queue overflow (possible data gap)')
        output.readline
        if limit == 'bytes'
          expect(output.readline.bytesize).to eq(8 * 1024 * 1024)
        else
          expect(1024.times.map { JSON.parse(output.readline)['id'] }).to eq((0...1024).to_a)
        end

        input.puts
        expect(JSON.parse(output.readline)).to eq('id' => 'resumed')
        Process.kill('TERM', process.pid)
        expect(process.value).to be_success
      end
    end
  end

  it 'drops a whole batch at the output byte limit and preserves the order of retained batches' do
    env = { 'BLOCK_STDOUT' => '1', 'OUTPUT_OVERFLOW' => '1' }
    run_recorder(env:) do |input, output, error, process|
      input.puts
      expect(3.times.map { error.gets }.last).to include('Output queue overflow (possible data gap)')
      output.readline
      3.times do |id|
        expect(JSON.parse(output.readline)).to eq('id' => id)
        output.readline
      end
      expect(JSON.parse(output.readline)).to eq('id' => 4)
      Process.kill('TERM', process.pid)
      expect(process.value).to be_success
    end
  end

  it 'reports a disconnect and shuts down while stdout remains full' do
    env = { 'BLOCK_STDOUT' => '1', 'DISCONNECT_ON_WAIT' => '1' }
    run_recorder(env:) do |input, _output, error, process|
      input.puts
      2.times { error.gets }
      expect(error.wait_readable(2)).not_to be_nil
      expect(error.gets).to include('Disconnected (possible data gap): connection lost')

      Process.kill('TERM', process.pid)
      expect(process.join(2)).not_to be_nil
      expect(process.value).to be_success
      expect(error.read).to eq("Stub client shut down\n")
    end
  end

  it 'reports overflow while stdout is blocked and resumes writing retained executions' do
    env = { 'BLOCK_STDOUT' => '1', 'CALLBACK_OVERFLOW' => '1' }
    run_recorder(env:) do |input, output, error, process|
      input.puts
      diagnostics = 3.times.map { error.gets }
      expect(diagnostics.last).to include(
        'Callback queue overflow (possible data gap) for lightning_executions_BTC_JPY'
      )
      expect(JSON.parse(output.gets)).to eq('payload' => 'x' * (2 * 1024 * 1024))

      Process.kill('TERM', process.pid)
      expect(process.value).to be_success
      expect(output.read).to be_empty
      expect(error.read).to eq("Stub client shut down\n")
    end
  end

  %w[Callback Output].product(%w[writable blocked]).each do |queue, state|
    it "retries a pending #{queue} overflow once on shutdown when stderr is #{state}" do
      env = { 'BLOCK_STDOUT' => '1', "#{queue.upcase}_OVERFLOW" => '1', 'STOP_ON_OVERFLOW' => state }
      run_recorder(env:) do |input, _output, error, process|
        input.puts
        expect(process.join(2)).not_to be_nil
        expect(process.value).to be_success
        diagnostics = error.read
        expect(diagnostics.lines.grep(/Overflow write attempted|Stub client shut down/).map(&:chomp)).to eq(
          ['Overflow write attempted', 'Stub client shut down', 'Overflow write attempted']
        )
        expect(diagnostics.scan("#{queue} queue overflow").size).to eq(state == 'writable' ? 1 : 0)
      end
    end
  end

  shared_examples 'a graceful recorder shutdown' do |signal|
    it "preserves the batch and shuts down on SIG#{signal}" do
      run_recorder do |input, output, error, process|
        input.puts
        records = 2.times.map { JSON.parse(output.gets) }
        expect(records).to eq(executions)
        expect(Bitflyer::MarketData.ohlcv(records, interval: 60)).to contain_exactly(
          start: Time.utc(2025), open: 100, high: 110, low: 100, close: 110, volume: 1.0
        )

        diagnostics = 4.times.map { error.gets }
        expected = [
          /\A\S+Z Connecting for lightning_executions_BTC_JPY/,
          /\A\S+Z Connection setup complete$/,
          /\A\S+Z Disconnected \(possible data gap\): connection lost/,
          /\A\S+Z Connection setup complete$/
        ]
        expect(diagnostics).to match(expected)
        Process.kill(signal, process.pid)
        expect(process.value).to be_success
        expect(output.read).to be_empty
        expect(error.read).to eq("Stub client shut down\n")
      end
    end
  end

  %w[INT TERM].each do |signal|
    { 'startup' => 'Connecting', 'reconnect' => 'Disconnected' }.each do |phase, diagnostic|
      it "shuts down on SIG#{signal} with a full stderr pipe at #{phase}" do
        run_recorder(env: { 'BLOCK_STDERR_AT' => diagnostic }) do |input, output, _error, process|
          input.puts if phase == 'reconnect'
          expect(output.each_line.find { |line| line == "Stderr pipe full\n" }).to eq("Stderr pipe full\n")

          Process.kill(signal, process.pid)
          expect(process.join(2)).not_to be_nil, 'Recorder did not exit within 2 seconds'
          expect(process.value).to be_success
        end
      end
    end

    include_examples 'a graceful recorder shutdown', signal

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

  {
    'a single object' => { 'id' => 17, 'price' => 100 },
    'a null entry' => [{ 'id' => 1 }, nil],
    'a scalar entry' => [{ 'id' => 1 }, 3],
    'an array entry after a full chunk' => [{ 'payload' => 'x' * 16_384 }, { 'id' => 2 }, []]
  }.each do |description, batch|
    context "with #{description}" do
      let(:executions) { batch }

      it 'reports the malformed batch and exits without writing any of it' do
        run_recorder do |input, output, error, process|
          input.puts
          expect(output.read).to be_empty
          expect(error.read).to include('Recording failed (ArgumentError): Expected an array of execution objects')
          expect(process.value.exitstatus).to eq(1)
        end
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

  describe 'subscription rejection after early connection setup' do
    let(:stub_client) do
      <<~RUBY
        require 'bitflyer'

        class Bitflyer::Realtime::Transport
          Frame = Data.define(:data)

          def connect(_url)
            @lifecycle.transport_opened(self)
            @lifecycle.transport_message(self, Frame.new('0{}'))
          end

          def closed? = false

          def send(_frame)
            return false unless yield

            STDIN.gets
            @lifecycle.transport_message(self, Frame.new('431["invalid channel"]'))
            true
          end
        end

        load ARGV.shift
      RUBY
    end

    it 'reports only connection setup until the server rejects the pending subscription' do
      run_recorder do |input, output, error, process|
        expect(error.gets).to include('Connecting for lightning_executions_BTC_JPY')
        expect(error.gets).to match(/\A\S+Z Connection setup complete$/)
        input.puts

        expect(output.read).to be_empty
        expect(error.read).to include('Subscription failed for lightning_executions_BTC_JPY', 'invalid channel')
        expect(process.value.exitstatus).to eq(1)
      end
    end
  end

  describe 'command-line arguments' do
    let(:usage) { "Usage: bitflyer-record-executions PRODUCT_CODE\n" }
    let(:stub_client) do
      <<~RUBY
        require 'bitflyer'

        def Bitflyer.realtime_client
          abort 'Unexpected client creation'
        end

        load ARGV.shift
      RUBY
    end

    %w[-h --help].each do |flag|
      it "prints usage to stdout for #{flag} without connecting" do
        run_recorder(arguments: [flag]) do |_input, output, error, process|
          expect(output.read).to eq(usage)
          expect(error.read).to be_empty
          expect(process.value.exitstatus).to eq(0)
        end
      end
    end

    [[], %w[BTC_JPY ETH_JPY], [''], ['btc_jpy'], ['BTC-JPY'], ['BTC__JPY'], ["BTC_JPY\n"]].each do |arguments|
      it "rejects #{arguments.inspect} before connecting" do
        run_recorder(arguments: arguments) do |_input, output, error, process|
          expect(output.read).to be_empty
          expect(error.read).to eq(usage)
          expect(process.value.exitstatus).to eq(1)
        end
      end
    end
  end
end
