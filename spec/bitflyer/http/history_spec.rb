# frozen_string_literal: true

require 'spec_helper'

describe 'HTTP history pagination' do
  let(:public_client) { Bitflyer.http_public_client }
  let(:private_client) { Bitflyer.http_private_client('test_key', 'test_secret') }

  shared_examples 'history record validation' do |client, iterator, endpoint|
    [nil, false, true, 9, 9.5, '9', []].each do |record|
      it "rejects #{record.inspect} in #{client}.#{iterator} before yielding any rows from the page" do
        source = public_send(client)
        allow(source).to receive(endpoint).and_return([{ 'id' => 10 }, record])

        yielded = []
        expect { source.public_send(iterator) { |entry| yielded << entry } }
          .to raise_error(Bitflyer::HTTP::InvalidHistoryIdError, /history record to be a Hash, got #{record.class}/)
        expect(yielded).to be_empty
      end
    end
  end

  include_examples 'history record validation', :public_client, :each_execution, :executions
  include_examples 'history record validation', :private_client, :each_execution, :executions
  include_examples 'history record validation', :private_client, :each_balance_history, :balance_history
end
