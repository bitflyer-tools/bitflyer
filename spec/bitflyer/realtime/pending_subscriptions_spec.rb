# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Bitflyer::Realtime::PendingSubscriptions do
  subject(:pending) { described_class.new { @now } }

  before { @now = 100_000 }

  it 'removes a queued request from both indexes before a replacement starts' do
    id = pending.enqueue(:ticker)
    expect(pending.by_id(id)).to be_queued
    expect(pending.by_channel(:ticker)).to equal(pending.by_id(id))
    pending.remove(:ticker)
    expect(pending.by_id(id)).to be_nil
    expect(pending.by_channel(:ticker)).to be_nil

    replacement = pending.enqueue(:ticker)
    expect(pending.start_write?(id)).to be(false)
    expect(pending.start_write?(replacement)).to be(true)
    expect(pending.by_channel(:ticker)).to be_started
  end

  it 'starts the deadline only once and removes a late response before polling' do
    id = pending.enqueue(:ticker)
    @now += 10_000
    expect(pending.start_write?(id)).to be(true)
    @now += 9_999
    expect(pending.start_write?(id)).to be(false)
    expect(pending.expire_runtime_request(:ticker)).to be_nil
    @now += 1
    expect(pending.expire_runtime_request(:ticker)).to be(true)
    expect(pending.by_id(id)).to be_nil
    expect(pending.by_channel(:ticker)).to be_nil
    expect(pending.expire_runtime).to be_empty
  end

  it 'checks only the first deadline when all runtime requests are unexpired' do
    1024.times { |i| pending.start_write?(pending.enqueue(:"channel#{i}")) }
    @now += 9_999
    expect(pending).to receive(:expire_runtime_request).once.with(:channel0, @now).and_call_original

    expect(pending.expire_runtime).to be_empty
    expect(pending.size).to eq(1024)
  end

  it 'expires shared deadlines in write order and gives a resubscription a new deadline' do
    pending.start_write?(pending.enqueue(:ticker))
    later = pending.enqueue(:later)
    %i[first second].each { |channel| pending.start_write?(pending.enqueue(channel)) }
    pending.remove(:ticker)
    @now += 1
    pending.start_write?(later)
    pending.start_write?(pending.enqueue(:ticker))

    @now += 9_999
    expect(pending.expire_runtime).to eq(%i[first second])
    @now += 1
    expect(pending.expire_runtime).to eq(%i[later ticker])
    expect(pending.size).to eq(0)
  end

  it 'counts each setup removal once and leaves runtime requests pending' do
    accepted = pending.enqueue(:accepted)
    pending.enqueue(:canceled)
    pending.mark_setup
    pending.start_write?(accepted)
    pending.enqueue(:runtime)
    pending.remove(:accepted)
    pending.remove(:accepted)
    expect(pending).to be_setup_pending
    pending.remove(:canceled)
    @now += 10_000
    expect(pending).not_to be_setup_pending
    expect(pending.expire_setup).to be_nil
    expect(pending.size).to eq(1)
  end

  it 'polls only runtime deadlines and invalidates both indexes on setup expiry' do
    setup = pending.enqueue(:setup)
    pending.mark_setup
    pending.start_write?(setup)
    pending.enqueue(:queued)
    runtime = pending.enqueue(:runtime)
    pending.start_write?(runtime)
    %i[@by_id @ids_by_channel].each do |name|
      index = pending.instance_variable_get(name)
      %i[each each_key each_value values filter_map].each { |method| expect(index).not_to receive(method) }
    end

    @now += 10_000
    expect(pending.expire_runtime).to eq([:runtime])
    expect(pending.by_id(runtime)).to be_nil
    expect(pending.by_channel(:runtime)).to be_nil
    expect(pending.expire_setup).to be(true)
    expect(pending).not_to be_setup_pending
    expect(pending.by_id(setup)).to be_nil
    expect(pending.by_channel(:queued)).to be_nil
    expect(pending.size).to eq(0)
  end
end
