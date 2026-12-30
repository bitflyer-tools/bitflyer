# frozen_string_literal: true

module Bitflyer
  module CLI
    def self.credentials
      key = ENV.fetch('BITFLYER_API_KEY', '')
      secret = ENV.fetch('BITFLYER_API_SECRET', '')
      return if blank?(key) || blank?(secret)

      [key, secret]
    end

    def self.blank?(value)
      value.to_s.match?(/\A[[:space:]]*\z/)
    end
  end
end
