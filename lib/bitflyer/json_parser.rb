# frozen_string_literal: true

require 'json'
require 'strscan'

module Bitflyer
  module JsonParser
    # Skip pairs of literal backslashes before checking the remaining escape.
    INVALID_ESCAPE = %r{(?<!\\)(?:\\\\)*+\\(?!["\\/bfnrt]|u\h{4})}

    def self.parse(json, decimal_class: nil)
      has_backslash = json.include?('\\')
      validate_syntax(json, has_backslash:)
      value = JSON.parse(json, decimal_class:)
      return value if decimal_class.nil? && json.ascii_only? && !has_backslash

      raise JSON::ParserError, 'Invalid Unicode in JSON string' unless valid_unicode?(value)

      value
    end

    def self.validate_syntax(json, has_backslash:)
      raise JSON::ParserError, 'Invalid JSON escape' if has_backslash && INVALID_ESCAPE.match?(json.b)

      if json.include?('/') && slash_outside_string?(json.b)
        raise JSON::ParserError, 'Unexpected slash outside JSON string'
      end

      validate_surrogates(json) if has_backslash && json.include?('\u')
    end
    private_class_method :validate_syntax

    # Some parsers combine a high surrogate with any following Unicode escape.
    # Skip escaped backslashes and valid pairs before matching lone surrogates.
    def self.validate_surrogates(json)
      scanner = StringScanner.new(json)
      while scanner.skip_until(/(?=\\\\|\\uD[89A-F]\h{2})/i)
        next if scanner.skip(/(?:\\\\|\\uD[89AB]\h{2}\\uD[C-F]\h{2})+/i)

        raise JSON::ParserError, 'Unpaired Unicode surrogate'
      end
    end
    private_class_method :validate_surrogates

    def self.valid_unicode?(value)
      case value
      when String then value.valid_encoding?
      when Array then value.all? { |item| valid_unicode?(item) }
      when Hash then valid_object_unicode?(value)
      else true
      end
    end
    private_class_method :valid_unicode?

    def self.valid_object_unicode?(value)
      value.each_pair do |key, item|
        return false unless key.valid_encoding? && valid_unicode?(item)
      end
      true
    end
    private_class_method :valid_object_unicode?

    # Some JSON parsers accept comments, but JSON only allows slashes inside strings.
    def self.slash_outside_string?(body)
      quoted = false
      scanner = StringScanner.new(body[0..body.rindex('/')].to_s)
      while scanner.skip_until(%r{\\.|["/]}m)
        # Only escape sequences match two bytes in the binary input.
        next if scanner.matched_size == 2

        if body.getbyte(scanner.pos - 1) == '/'.ord
          return true unless quoted
        else
          quoted = !quoted
        end
      end
      false
    end
    private_class_method :slash_outside_string?
  end
  private_constant :JsonParser
end
