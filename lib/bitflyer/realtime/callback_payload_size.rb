# frozen_string_literal: true

require 'json'
require_relative 'execution_decimal'

module Bitflyer
  module Realtime
    class CallbackPayloadSize
      ESCAPED_CHARACTERS = /["\\\x00-\x1f]/
      private_constant :ESCAPED_CHARACTERS

      def self.measure(payload, budget, &)
        new(budget, &).measure(payload)
      end

      def initialize(budget, &refresh_budget)
        @budget = budget
        @refresh_budget = refresh_budget
        @bytes = 0
      end

      def measure(payload)
        catch(:callback_payload_too_large) do
          measure_value(payload)
          @bytes
        end
      end

      private

      # Socket.IO payloads come from JSON.parse, so object keys and strings are already UTF-8.
      def measure_value(value)
        ensure_capacity(@bytes + 1) if @bytes == @budget

        case value
        when String then measure_string(value)
        when Array then measure_array(value)
        when Hash then measure_object(value)
        when Integer then measure_integer(value)
        else consume(encoded_size(value))
        end
      end

      def encoded_size(value)
        return value.token.bytesize if value.instance_of?(ExecutionDecimal)

        JSON.generate(value, allow_nan: true).bytesize
      end

      def measure_integer(integer)
        return consume(integer.to_s.bytesize) if integer.bit_length <= 63

        magnitude = integer.abs
        # A lower bound on log10(2) lets oversized integers fail before constructing a power of ten.
        digits = ((magnitude.bit_length - 1) * 301_029_995 / 1_000_000_000) + 1
        consume(digits + (integer.negative? ? 1 : 0))
        boundary = 10.pow(digits).to_i
        while magnitude >= boundary
          consume(1)
          boundary *= 10
        end
      end

      def measure_array(array)
        consume(2 + [array.length - 1, 0].max)
        array.each { |value| measure_value(value) }
      end

      def measure_object(object)
        consume(2 + object.length + [object.length - 1, 0].max)
        object.each_pair do |key, value|
          measure_string(key)
          measure_value(value)
        end
      end

      def measure_string(string)
        consume(string.bytesize + 2)
        return unless ESCAPED_CHARACTERS.match?(string)

        string.each_byte do |byte|
          case byte
          when 8, 9, 10, 12, 13, 34, 92 then consume(1) # \b, \t, \n, \f, \r, \" and \\
          when 0..31 then consume(5) # \u00XX
          end
        end
      end

      def consume(bytes)
        total = @bytes + bytes
        ensure_capacity(total) if total > @budget
        @bytes = total
      end

      def ensure_capacity(total)
        while total > @budget
          available = @refresh_budget&.call
          throw :callback_payload_too_large unless available && available > @budget

          @budget = available
        end
      end
    end
    private_constant :CallbackPayloadSize
  end
end
