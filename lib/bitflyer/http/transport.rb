# frozen_string_literal: true

require 'net/http'

module Bitflyer
  module HTTP
    module BoundedResponseLineReads
      attr_accessor :line_bytes_remaining, :line_limit_error

      def readuntil(terminator, ignore_eof = nil, limit: nil)
        remaining = line_bytes_remaining
        return super(terminator, ignore_eof) if remaining.nil? && limit.nil?
        return super if remaining.nil?

        line = if limit && limit < remaining
                 super(terminator, false, limit: limit)
               else
                 read_bounded_line(terminator, remaining)
               end
        self.line_bytes_remaining = remaining - line.bytesize
        line
      end

      private

      def read_bounded_line(terminator, remaining)
        length = bounded_line_length(terminator, remaining)
        raise line_limit_error if length > remaining

        rbuf_consume(length)
      end

      # Use Net::BufferedIO's buffer so read-ahead remains available to the body reader.
      def bounded_line_length(terminator, remaining)
        offset = @rbuf_offset
        loop do
          index = @rbuf.index(terminator, offset)
          return index + terminator.bytesize - @rbuf_offset if index

          raise line_limit_error if rbuf_size >= remaining

          offset = @rbuf.bytesize
          rbuf_fill
        end
      end
    end
    private_constant :BoundedResponseLineReads

    module ProxyConnectHeaderReads
      def read_new(socket)
        if Thread.current[:bitflyer_proxy_connect]
          Thread.current[:bitflyer_proxy_connect] = nil
          socket.extend(BoundedResponseLineReads)
          socket.line_limit_error = ResponseHeadersTooLargeError
          socket.line_bytes_remaining = MAX_RESPONSE_HEADER_BYTES
        end

        super
      end
    end
    private_constant :ProxyConnectHeaderReads
    Net::HTTPResponse.singleton_class.prepend(ProxyConnectHeaderReads)

    class Transport < Net::HTTP
      private

      def connect
        # The first response parser call during a proxied TLS connection reads CONNECT.
        previous = true if Thread.current[:bitflyer_proxy_connect]
        begin
          Thread.current[:bitflyer_proxy_connect] = (use_ssl? && proxy?) || nil
          super
        ensure
          Thread.current[:bitflyer_proxy_connect] = previous
        end
      end

      def begin_transport(request)
        super
        @socket.extend(BoundedResponseLineReads) unless @socket.is_a?(BoundedResponseLineReads)
        @socket.line_limit_error = ResponseHeadersTooLargeError
        @socket.line_bytes_remaining = MAX_RESPONSE_HEADER_BYTES
      end

      def transport_request(request, &on_response)
        # @type var read_body: ^(Net::HTTPResponse) -> void
        read_body = lambda do |response|
          @socket.line_limit_error = ResponseChunkMetadataTooLargeError
          @socket.line_bytes_remaining = response.chunked? ? MAX_RESPONSE_CHUNK_METADATA_BYTES : nil
          on_response&.call(response)
        end
        super(request, &read_body)
      end
    end
    private_constant :Transport
  end
end
