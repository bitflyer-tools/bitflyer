# frozen_string_literal: true

require 'open3'
require 'pty'
require 'rbconfig'
require 'timeout'
require 'tmpdir'

describe 'exe/bitflyer-console' do
  let(:exe) { File.expand_path('../../exe/bitflyer-console', __dir__) }
  let(:gemspec) { Gem::Specification.load(File.expand_path('../../bitflyer.gemspec', __dir__)) }

  let(:input) do
    <<~'RUBY'
      puts "PUBLIC_CLIENT_CLASS=#{public_client.class.name}"
      puts "PRIVATE_CLIENT_CLASS=#{private_client&.class&.name || 'nil'}"
      exit
    RUBY
  end

  def run_console(env)
    Open3.capture3(env, RbConfig.ruby, exe, stdin_data: input)
  end

  def run_interactive_console(env, commands)
    transcript = +''
    PTY.spawn(env, RbConfig.ruby, exe) do |output, terminal, pid|
      terminal.write(commands)
      status = Timeout.timeout(10) do
        loop { transcript << output.readpartial(4096) }
      rescue EOFError, Errno::EIO
        Process.wait2(pid).last
      end
      expect(status.success?).to be(true), transcript
    end
    transcript
  end

  it 'is listed as a gem executable' do
    expect(gemspec.executables).to include('bitflyer-console')
  end

  it 'requires an IRB version with IRB.initialized? for authenticated sessions' do
    irb = gemspec.runtime_dependencies.find { |dependency| dependency.name == 'irb' }

    expect(irb.requirement).not_to be_satisfied_by(Gem::Version.new('1.11.0'))
    expect(irb.requirement).to be_satisfied_by(Gem::Version.new('1.12.0'))
  end

  {
    'neither credential is set' => [nil, nil],
    'only the key is set' => ['key', nil],
    'only the secret is set' => [nil, 'secret']
  }.each do |description, (key, secret)|
    it "exposes only the public client when #{description}" do
      stdout, stderr, status = run_console('BITFLYER_API_KEY' => key, 'BITFLYER_API_SECRET' => secret)

      expect(status.success?).to be(true), stderr
      expect(stdout).to include('public_client is ready.')
      expect(stdout.lines(chomp: true)).to include('PUBLIC_CLIENT_CLASS=Bitflyer::HTTP::Public::Client',
                                                   'PRIVATE_CLIENT_CLASS=nil')
    end
  end

  it 'exposes the private client when credentials are set' do
    stdout, stderr, status = run_console('BITFLYER_API_KEY' => 'key', 'BITFLYER_API_SECRET' => 'secret')

    expect(status.success?).to be(true), stderr
    expect(stdout).to include('public_client and private_client are ready')
    expect(stdout.lines(chomp: true)).to include('PUBLIC_CLIENT_CLASS=Bitflyer::HTTP::Public::Client',
                                                 'PRIVATE_CLIENT_CLASS=Bitflyer::HTTP::Private::Client')
  end

  it 'leaves persistent history untouched in an authenticated interactive session' do
    Dir.mktmpdir do |dir|
      history = File.join(dir, 'history')
      File.write(history, "previous_input\n")
      irbrc = File.join(dir, 'irbrc')
      File.write(irbrc, <<~RUBY)
        IRB.conf[:HISTORY_FILE] = #{history.inspect}
        IRB.conf[:SAVE_HISTORY] = 1000
      RUBY
      env = { 'IRBRC' => irbrc, 'INPUTRC' => File::NULL, 'TERM' => 'xterm',
              'BITFLYER_API_KEY' => 'dummy-key', 'BITFLYER_API_SECRET' => 'dummy-secret' }
      commands = "puts private_client.class.name, 'dummy-sensitive-value'\nexit\n"

      transcript = run_interactive_console(env, commands)

      expect(transcript).to include("Bitflyer::HTTP::Private::Client\r\ndummy-sensitive-value\r\n")
      expect(File.read(history)).to eq("previous_input\n")
    end
  end
end
