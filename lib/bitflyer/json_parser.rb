# frozen_string_literal: true

require 'json'

module Bitflyer
  module JsonParser
    def self.parse(json, decimal_class: nil)
      if json.include?('/') && slash_outside_string?(json.b)
        raise JSON::ParserError, 'Unexpected slash outside JSON string'
      end

      JSON.parse(json, decimal_class:)
    end

    # Some JSON parsers accept comments, but JSON only allows slashes inside strings.
    def self.slash_outside_string?(body)
      quoted = false
      prefix = body[0..body.rindex('/')].to_s
      prefix.scan(%r{\\.|["/]}m) do |token|
        return true if token == '/' && !quoted

        quoted = !quoted if token == '"'
      end
      false
    end
    private_class_method :slash_outside_string?
  end
  private_constant :JsonParser
end
