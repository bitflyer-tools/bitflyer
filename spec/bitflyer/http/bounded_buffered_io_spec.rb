# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

describe Bitflyer::HTTP.const_get(:BoundedBufferedIO) do
  subject(:socket) { described_class.new(StringIO.new("A: 1\r\nB: 2\r\n".b)) }

  before do
    socket.line_limit_error = Bitflyer::HTTP::ResponseHeadersTooLargeError
    socket.line_bytes_remaining = 11
  end

  it 'counts a line at the per-read limit against the total header budget' do
    expect(socket.readuntil("\n", limit: 6)).to eq("A: 1\r\n")
    expect { socket.readuntil("\n", limit: 6) }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
  end

  it 'rejects a line exceeding the per-read limit even when the header budget allows it' do
    expect { socket.readuntil("\n", limit: 5) }.to raise_error(Net::ReadLimitExceeded)
  end
end
