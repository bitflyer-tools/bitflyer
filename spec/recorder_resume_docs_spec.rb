# frozen_string_literal: true

require 'json'
require 'open3'
require 'tmpdir'

describe 'Recorder resume documentation' do
  let(:commands) do
    guide = File.read(File.expand_path('../docs/realtime.md', __dir__))
    section = guide.split(/^### Resume a capture\n/, 2).fetch(1).split(/^## /).first
    section.scan(/^```sh\n(.*?)^```$/m).flatten
  end

  let(:complete_lines) { [{ id: 1, note: '€' }, { id: 2 }].map { |record| JSON.generate(record) }.join("\n") + "\n" }
  let(:fragment) { '{"id":3' }
  let(:next_line) { "{\"id\":4}\n" }

  def run_example(command, directory)
    recorder = File.join(directory, 'bitflyer-record-executions')
    File.write(recorder, "#!/bin/sh\nprintf '%s\\n' '#{next_line.chomp}'\n")
    File.chmod(0o755, recorder)
    env = { 'PATH' => "#{directory}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}" }
    _, stderr, status = Open3.capture3(env, 'sh', '-c', command, chdir: directory)
    expect(status).to be_success, stderr
  end

  {
    'an interrupted final record' => [:complete_lines, :fragment],
    'a complete capture' => [:complete_lines],
    'a fragment with no complete records' => [:fragment],
    'an empty capture' => []
  }.each do |description, parts|
    it "appends an independently parseable record after #{description}" do
      Dir.mktmpdir do |directory|
        capture = File.join(directory, 'btc-jpy.ndjson')
        File.binwrite(capture, parts.map { |part| public_send(part) }.join)

        run_example(commands.fetch(0), directory)

        retained = parts.include?(:complete_lines) ? complete_lines : ''
        expect(File.binread(capture)).to eq((retained + next_line).b)
        expect(JSON.parse(File.readlines(capture).last)).to eq('id' => 4)
      end
    end
  end

  it 'resumes into a new file while preserving the interrupted capture' do
    Dir.mktmpdir do |directory|
      capture = File.join(directory, 'btc-jpy.ndjson')
      File.binwrite(capture, complete_lines + fragment)

      run_example(commands.fetch(1), directory)

      expect(File.binread(capture)).to eq((complete_lines + fragment).b)
      expect(JSON.parse(File.read(File.join(directory, 'btc-jpy-next.ndjson')))).to eq('id' => 4)
    end
  end
end
