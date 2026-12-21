# frozen_string_literal: true

require 'json'

module Bitflyer
  module ResponseJSON
    # Skip pairs of literal backslashes before checking the remaining escape.
    INVALID_ESCAPE = %r{(?<!\\)(?:\\\\)*+\\(?!["\\/bfnrt]|u\h{4})}

    def self.parse(source, decimal_class: nil)
      raise JSON::ParserError, 'Invalid JSON escape' if INVALID_ESCAPE.match?(source.b)

      decimal_class ? JSON.parse(source, decimal_class: decimal_class) : JSON.parse(source)
    end
  end
  private_constant :ResponseJSON
end
