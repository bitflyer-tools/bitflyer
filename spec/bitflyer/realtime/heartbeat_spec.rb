# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::Heartbeat do
  describe '#setup' do
    it 'sets the effective heartbeat timings in milliseconds' do
      connection = instance_double(Bitflyer::Realtime::ConnectionLifecycle)
      heartbeat = described_class.new(connection, ->(_) {})

      heartbeat.setup(interval_ms: 1_000, timeout_ms: 0)

      expect(heartbeat.ping_interval).to eq(1_000)
      expect(heartbeat.ping_timeout).to eq(0)
    end
  end

  it 'allows an immediate retry when the ping thread cannot start' do
    transport = instance_double(Bitflyer::Realtime::Transport)
    connection = instance_double(Bitflyer::Realtime::ConnectionLifecycle, transport: transport, inactive?: false)
    allow(connection).to receive(:synchronize).and_yield
    heartbeat = described_class.new(connection, ->(_) {})
    now = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }
    heartbeat.setup(interval_ms: 100, timeout_ms: 50)

    now = 100
    allow(Thread).to receive(:new).and_raise(ThreadError, 'cannot start ping thread')
    expect { heartbeat.schedule_ping(transport) }.to raise_error(ThreadError, 'cannot start ping thread')

    expect(transport).to receive(:send).with('2', after_write: kind_of(Proc)) do |_, after_write:|
      after_write.call
      true
    end
    heartbeat.send_ping
  end

  it 'expires the pong deadline while a later frame is still being written' do
    transport = Bitflyer::Realtime::Transport.new
    stalled = Queue.new
    resume = Queue.new
    stall_write_after_ping(transport, stalled, resume)
    heartbeat = heartbeat_for(transport)
    now = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :millisecond) { now }

    heartbeat.setup(interval_ms: 1, timeout_ms: 100)
    now = 1
    writer = heartbeat.schedule_ping(transport)
    expect(stalled.pop(timeout: 5)).to be(true)

    now = 100
    heartbeat.wait_pong
    expect(transport).to be_open

    now = 101
    heartbeat.receive_pong
    heartbeat.wait_pong
    expect(transport).to be_closed
    expect(writer).to be_alive
  ensure
    resume&.close
    writer&.join(5)
  end

  def heartbeat_for(transport)
    lock = Mutex.new

    connection = instance_double(Bitflyer::Realtime::ConnectionLifecycle, transport: transport, inactive?: false)
    allow(connection).to receive(:synchronize) { |&block| lock.synchronize(&block) }
    described_class.new(connection, ->(_) {})
  end

  def stall_write_after_ping(transport, stalled, resume)
    socket = double('socket', close: nil)
    driver = instance_double(WebSocket::Driver, state: :open, close: nil)
    transport.instance_variable_set(:@socket, socket)
    transport.instance_variable_set(:@driver, driver)
    allow(driver).to receive(:text) do |data|
      transport.write(data)
      true
    end

    allow(transport).to receive(:encode_text).and_wrap_original do |encode, *args|
      encode.call(*args).tap { transport.write('later') }
    end
    allow(socket).to receive(:write).with('2').and_return(1)
    allow(socket).to receive(:write).with('later') do
      stalled << true
      resume.pop
      5
    end
  end
end
