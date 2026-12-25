# frozen_string_literal: true

require 'json'
require 'open3'
require 'tmpdir'

describe 'Recorder candle documentation' do
  let(:example) do
    guide = File.read(File.expand_path('../docs/realtime.md', __dir__))
    section = guide.split(/^## Record live executions\n/, 2).fetch(1).split(/^### /).first
    section.scan(/^```ruby\n(.*?)^```$/m).flatten.fetch(0)
  end

  let(:execution) { { id: 1, exec_date: '2026-01-01T00:00:01Z', price: 100, size: 0.5 } }
  let(:candle) { { start: Time.utc(2026), open: 100, high: 100, low: 100, close: 100, volume: 0.5 } }
  let(:fragment) { '{"id":' }

  def run_example(capture)
    Dir.mktmpdir do |directory|
      File.binwrite(File.join(directory, 'btc-jpy.ndjson'), capture)
      Open3.capture3(RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', example, chdir: directory)
    end
  end

  it 'prints candles for complete records before an unterminated fragment' do
    stdout, stderr, status = run_example("#{JSON.generate(execution)}\n#{fragment}")

    expect(status).to be_success, stderr
    expect(stdout).to eq("#{[candle].inspect}\n")
  end

  it 'follows the installed JSON parser for a complete record with a comment' do
    record = "#{JSON.generate(execution).insert(1, '/*comment*/')}\n"
    stdout, stderr, status = run_example(record)

    if parser_accepts?(record)
      expect(status).to be_success, stderr
      expect(stdout).to eq("#{[candle].inspect}\n")
    else
      expect(status).not_to be_success
      expect(stderr).to include('JSON::ParserError')
    end
  end

  it 'raises a parse error for a malformed newline-terminated record' do
    _, stderr, status = run_example("#{JSON.generate(execution)}\n#{fragment}\n")

    expect(status).not_to be_success
    expect(stderr).to include('JSON::ParserError')
  end

  def parser_accepts?(record)
    JSON.parse(record)
    true
  rescue JSON::ParserError
    false
  end
end
