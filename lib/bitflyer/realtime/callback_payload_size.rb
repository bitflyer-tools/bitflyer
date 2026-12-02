# frozen_string_literal: true

require 'json'

module Bitflyer
  module Realtime
    module CallbackPayloadSize
      extend self

      ESCAPED_CHARACTERS = /["\\\x00-\x1f]/
      private_constant :ESCAPED_CHARACTERS

      def measure(payload, budget)
        catch(:callback_payload_too_large) { budget - remaining_after(payload, budget) }
      end

      private

      # Socket.IO payloads come from JSON.parse, so object keys and strings are already UTF-8.
      def remaining_after(value, budget)
        throw :callback_payload_too_large if budget.zero?

        case value
        when String then remaining_after_string(value, budget)
        when Array then remaining_after_array(value, budget)
        when Hash then remaining_after_object(value, budget)
        when Integer then remaining_after_integer(value, budget)
        else consume(budget, JSON.generate(value, allow_nan: true).bytesize)
        end
      end

      def remaining_after_integer(integer, budget)
        return consume(budget, integer.to_s.bytesize) if integer.bit_length <= 63

        magnitude = integer.abs
        # A lower bound on log10(2) lets oversized integers fail before constructing a power of ten.
        digits = ((magnitude.bit_length - 1) * 301_029_995 / 1_000_000_000) + 1
        remaining = consume(budget, digits + (integer.negative? ? 1 : 0))
        boundary = 10.pow(digits).to_i
        while magnitude >= boundary
          remaining = consume(remaining, 1)
          boundary *= 10
        end
        remaining
      end

      def remaining_after_array(array, budget)
        budget = consume(budget, 2 + [array.length - 1, 0].max)
        array.reduce(budget) { |remaining, value| remaining_after(value, remaining) }
      end

      def remaining_after_object(object, budget)
        budget = consume(budget, 2 + object.length + [object.length - 1, 0].max)
        object.each_pair do |key, value|
          budget = remaining_after_string(key, budget)
          budget = remaining_after(value, budget)
        end
        budget
      end

      def remaining_after_string(string, budget)
        budget = consume(budget, string.bytesize + 2)
        return budget unless ESCAPED_CHARACTERS.match?(string)

        string.scan(ESCAPED_CHARACTERS) do |character|
          budget = consume(budget, "\b\t\n\f\r\"\\".include?(character.to_s) ? 1 : 5)
        end
        budget
      end

      def consume(budget, bytes)
        throw :callback_payload_too_large if bytes > budget

        budget - bytes
      end
    end
    private_constant :CallbackPayloadSize
  end
end
