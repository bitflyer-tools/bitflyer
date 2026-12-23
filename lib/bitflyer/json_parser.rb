# frozen_string_literal: true

require 'json'

module Bitflyer
  module JsonParser
    def self.parse(json, decimal_class: nil)
      if json.include?('/') && slash_outside_string?(json)
        raise JSON::ParserError, 'Unexpected slash outside JSON string'
      end

      JSON.parse(json, decimal_class:)
    end

    # Some JSON parsers accept comments, but JSON only allows slashes inside strings.
    def self.slash_outside_string?(body)
      quoted = false
      escaped = false
      body.each_byte do |byte|
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif byte == '"'.ord
          quoted = !quoted
        elsif byte == '/'.ord && !quoted
          return true
        end
      end
      false
    end
    private_class_method :slash_outside_string?
  end
  private_constant :JsonParser
end
