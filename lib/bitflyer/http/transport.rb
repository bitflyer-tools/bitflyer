# frozen_string_literal: true

require 'net/http'

module Bitflyer
  module HTTP
    module BoundedLineReads
      def limit_line_reads(remaining, error_class)
        @line_bytes_remaining = remaining
        @line_limit_error = error_class
      end

      def readuntil(terminator, ignore_eof = nil)
        remaining = @line_bytes_remaining
        return super if remaining.nil?

        length = bounded_line_length(terminator, ignore_eof, remaining)
        raise @line_limit_error if length > remaining

        @line_bytes_remaining = remaining - length
        rbuf_consume(length)
      end

      private

      # Use Net::BufferedIO's buffer so read-ahead remains available to the body reader.
      def bounded_line_length(terminator, ignore_eof, remaining)
        offset = @rbuf_offset
        loop do
          index = @rbuf.index(terminator, offset)
          return index + terminator.bytesize - @rbuf_offset if index

          raise @line_limit_error if rbuf_size > remaining

          offset = @rbuf.bytesize
          rbuf_fill
        end
      rescue EOFError
        raise unless ignore_eof

        rbuf_size
      end
    end
    private_constant :BoundedLineReads

    class Transport < Net::HTTP
      private

      def begin_transport(request)
        super
        @socket.extend(BoundedLineReads) unless @socket.is_a?(BoundedLineReads)
        @socket.limit_line_reads(MAX_RESPONSE_HEADER_BYTES, ResponseHeadersTooLargeError)
      end

      def transport_request(request, &on_response)
        # @type var read_body: ^(Net::HTTPResponse) -> void
        read_body = lambda do |response|
          limit = MAX_RESPONSE_CHUNK_METADATA_BYTES if response.chunked?
          @socket.limit_line_reads(limit, ResponseChunkMetadataTooLargeError)
          on_response&.call(response)
        end
        super(request, &read_body)
      end
    end
    private_constant :Transport
  end
end
