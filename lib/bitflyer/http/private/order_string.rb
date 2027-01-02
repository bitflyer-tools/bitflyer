# frozen_string_literal: true

module Bitflyer
  module HTTP
    module Private
      module OrderString
        def self.normalize(value)
          case value
          when String, Symbol then utf8(value)
          else value
          end
        end

        def self.utf8(value)
          encoded = value.to_s.encode(Encoding::UTF_8)
          raise ArgumentError, 'invalid UTF-8 order string' unless encoded.valid_encoding?

          encoded
        rescue EncodingError => e
          raise ArgumentError, e.message
        end
      end
      private_constant :OrderString
    end
  end
end
