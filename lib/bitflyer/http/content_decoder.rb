# frozen_string_literal: true

require 'net/http'

module Bitflyer
  module HTTP
    module ContentDecoder
      GZIP_INPUT_BYTES = 256

      def self.each_response_chunk(response, &)
        encoding = response['content-encoding']
        return response.read_body(&) if encoding.nil? || encoding.casecmp?('identity')

        encoding = encoding.downcase
        decode = Net::HTTP::HAVE_ZLIB && response.decode_content && !response['content-range']
        unless decode && %w[gzip x-gzip deflate].include?(encoding)
          raise Net::HTTPBadResponse, 'Unsupported Content-Encoding'
        end

        response.decode_content = false
        decode_chunks(encoding, response.enum_for(:read_body), &)
      end

      def self.decode_chunks(encoding, chunks, &block)
        deflate = encoding == 'deflate'
        inflater = Zlib::Inflate.new(deflate ? Zlib::MAX_WBITS : 16 + Zlib::MAX_WBITS)
        begin
          result = chunks.each do |chunk|
            if deflate
              inflate_deflate_chunk(inflater, chunk, &block)
            else
              inflate_members(inflater, chunk, &block)
            end
          end
          inflater.finish unless result.nil? || inflater.finished?
          result
        ensure
          inflater.close
        end
      end

      def self.inflate_deflate_chunk(inflater, chunk)
        raise Zlib::DataError, 'Trailing bytes after deflate stream' if inflater.finished?

        end_offset = inflater.total_in + chunk.bytesize
        inflater.inflate(chunk) do |output|
          yield output
          nil
        end
        return unless inflater.finished? && inflater.total_in < end_offset

        raise Zlib::DataError, 'Trailing bytes after deflate stream'
      end
      private_class_method :inflate_deflate_chunk

      def self.inflate_members(inflater, chunk)
        offset = 0
        while offset < chunk.bytesize
          inflater.reset if inflater.finished?
          # Ruby zlib copies unused input at member boundaries, so bound the lookahead.
          input = chunk.byteslice(offset, GZIP_INPUT_BYTES) || ''
          previous_input = inflater.total_in
          inflater.inflate(input) do |output|
            yield output
            nil
          end
          offset += inflater.finished? ? inflater.total_in - previous_input : input.bytesize
        end
      end
      private_class_method :inflate_members
    end
    private_constant :ContentDecoder
  end
end
