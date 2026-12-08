# frozen_string_literal: true

D = Steep::Diagnostic

target :lib do
  signature 'sig', 'sig-private'
  check 'lib'
  check 'spec/typecheck'

  library 'forwardable', 'json', 'net-http', 'openssl', 'resolv', 'securerandom', 'socket', 'timeout', 'time', 'uri'
  library 'zlib'

  configure_code_diagnostics(D::Ruby.strict)
end
