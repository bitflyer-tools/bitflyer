# frozen_string_literal: true

require 'delegate'

module RealtimeTransports
  def build_transport
    lifecycle = SimpleDelegator.new(nil)
    Bitflyer::Realtime::Transport.new(lifecycle: lifecycle).tap do |transport|
      lifecycle_bindings[transport] = ->(connection) { lifecycle.__setobj__(connection) }
    end
  end

  def capture_lifecycle(socket, handlers)
    lifecycle_bindings[socket] = lambda do |lifecycle|
      handlers[:open] = -> { lifecycle.transport_opened(socket) }
      handlers[:message] = ->(payload) { lifecycle.transport_message(socket, payload) }
      handlers[:close] = lambda do |error, complete = -> {}|
        lifecycle.handle_close(socket: socket, error: error, complete_close: complete)
      end
    end
  end

  def stub_transports(*transports)
    allow(Bitflyer::Realtime::Transport).to receive(:new) do |lifecycle:, **|
      socket = transports.size > 1 ? transports.shift : transports.first
      lifecycle_bindings[socket]&.call(lifecycle)
      socket
    end
  end

  private

  def lifecycle_bindings
    @lifecycle_bindings ||= {}
  end
end
