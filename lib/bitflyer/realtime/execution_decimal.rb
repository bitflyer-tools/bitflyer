# frozen_string_literal: true

module Bitflyer
  module Realtime
    # JSON.parse supplies a validated number token, safe to emit without quotes.
    ExecutionDecimal = Data.define(:token)

    class ExecutionDecimal
      def to_json(*) = token
    end
  end
end
