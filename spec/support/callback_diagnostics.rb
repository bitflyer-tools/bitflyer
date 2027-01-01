# frozen_string_literal: true

require 'timeout'

module CallbackDiagnostics
  def wait_for_diagnostic
    dispatcher = Bitflyer::Realtime::CallbackDispatcher
    lock = dispatcher.const_get(:DIAGNOSTIC_LOCK)
    Timeout.timeout(5) do
      Thread.pass while lock.synchronize { dispatcher.instance_variable_get(:@diagnostic_output) }
    end
  end
end
