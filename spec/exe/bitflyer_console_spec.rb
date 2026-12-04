# frozen_string_literal: true

require 'open3'
require 'rbconfig'

describe 'exe/bitflyer-console' do
  let(:exe) { File.expand_path('../../exe/bitflyer-console', __dir__) }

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

  it 'is listed as a gem executable' do
    gemspec = Gem::Specification.load(File.expand_path('../../bitflyer.gemspec', __dir__))

    expect(gemspec.executables).to include('bitflyer-console')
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
end
