# frozen_string_literal: true

require 'open3'
require 'tmpdir'

describe 'Private HTTP CSV export documentation' do
  let(:documentation) { File.read(File.expand_path('../docs/private-http.md', __dir__)) }

  {
    'executions' => 'fills.csv',
    'balance-history' => 'balance.csv'
  }.each do |dataset, filename|
    it "creates a private #{dataset} CSV and refuses to overwrite it" do
      example = documentation.scan(/^```sh\n(.*?)^```$/m).flatten.find do |script|
        script.include?("bitflyer-export #{dataset} ")
      end
      expect(example).not_to be_nil

      Dir.mktmpdir do |directory|
        File.write(File.join(directory, 'bitflyer-export'), <<~'SH')
          #!/bin/sh
          printf '%s\n' "$EXPORT_TEST_OUTPUT"
        SH
        File.chmod(0o700, File.join(directory, 'bitflyer-export'))
        csv = File.join(directory, filename)
        _, stderr, status = run_export_example(example, directory, "id\n42")

        expect(status).to be_success, stderr
        expect(File.stat(csv).mode & 0o777).to eq(0o600)
        expect(File.read(csv)).to eq("id\n42\n")

        File.chmod(0o644, csv)
        _, _, status = run_export_example(example, directory, "id\n43")

        expect(status).not_to be_success
        expect(File.read(csv)).to eq("id\n42\n")
        expect(File.stat(csv).mode & 0o777).to eq(0o644)
      end
    end
  end

  def run_export_example(example, directory, output)
    env = { 'PATH' => "#{directory}:#{ENV.fetch('PATH')}", 'EXPORT_TEST_OUTPUT' => output }
    Open3.capture3(env, '/bin/sh', '-c', "umask 022\n#{example}", chdir: directory)
  end
end
