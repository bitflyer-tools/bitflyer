# frozen_string_literal: true

module Bitflyer
  module HTTP
    module Private
      class RequestNumberValidator
        def self.validate_json_number(field, value)
          return if value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

          raise ArgumentError, "#{field} must be an Integer or a finite Float"
        end

        def self.validate_integer(field, value)
          raise ArgumentError, "#{field} must be an Integer" unless value.is_a?(Integer)
        end
      end
      private_constant :RequestNumberValidator
    end
  end
end
