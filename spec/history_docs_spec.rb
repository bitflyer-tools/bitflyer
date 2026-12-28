# frozen_string_literal: true

require 'spec_helper'

describe 'README history page errors' do
  let(:readme) { File.read(File.expand_path('../README.md', __dir__)) }

  it 'documents the missing ID exception for execution history' do
    client = Bitflyer::HTTP::Public::Client.new
    allow(client).to receive(:executions).and_return([{}])

    expect { client.each_execution.to_a }.to raise_error(Bitflyer::HTTP::InvalidHistoryIdError) do |error|
      expect(readme).to include("| A record is not a JSON object or lacks the `id` key | `#{error.class}` |")
    end
  end

  it 'documents the missing ID exception for balance history' do
    client = Bitflyer.http_private_client('test_key', 'test_secret')
    allow(client).to receive(:balance_history).and_return([{}])

    expect { client.each_balance_history.to_a }.to raise_error(Bitflyer::HTTP::InvalidHistoryIdError) do |error|
      expect(readme).to include("| A record is not a JSON object or lacks the `id` key | `#{error.class}` |")
    end
  end
end
