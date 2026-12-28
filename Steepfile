# frozen_string_literal: true

D = Steep::Diagnostic

target :lib do
  signature 'sig', 'sig-private'
  check 'lib'
  check 'spec/typecheck'

  library 'date', 'forwardable', 'json', 'net-http', 'openssl', 'resolv', 'securerandom', 'socket', 'timeout', 'time'
  library 'strscan', 'uri', 'zlib'

  configure_code_diagnostics(D::Ruby.strict)
end
