# frozen_string_literal: true

require 'bitflyer/version'
require 'bitflyer/http'
require 'bitflyer/market_data'
require 'bitflyer/realtime'

module Bitflyer
  def realtime_client(key = nil, secret = nil, decimal_class: nil, cancel_connect: nil)
    Bitflyer::Realtime::Client.new(key, secret, decimal_class:, cancel_connect:)
  end

  def http_public_client
    Bitflyer::HTTP::Public::Client.new
  end

  def http_private_client(key, secret, decimal_class: nil)
    Bitflyer::HTTP::Private::Client.new(key, secret, decimal_class: decimal_class)
  end

  module_function :realtime_client, :http_public_client, :http_private_client
end
