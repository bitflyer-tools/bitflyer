# frozen_string_literal: true

require 'net/http'

module Bitflyer
  module HTTP
    module BoundedHeaderReads
      attr_accessor :header_bytes_remaining

      def readuntil(terminator, ignore_eof = nil, limit: nil)
        remaining = header_bytes_remaining
        return super(terminator, ignore_eof) if remaining.nil? && limit.nil?
        return super if remaining.nil?

        line = if limit && limit < remaining
                 super
               else
                 read_header_line(terminator, ignore_eof, remaining)
               end
        self.header_bytes_remaining = remaining - line.bytesize
        line
      end

      private

      def read_header_line(terminator, ignore_eof, remaining)
        length = bounded_line_length(terminator, ignore_eof, remaining)
        raise ResponseHeadersTooLargeError if length > remaining

        rbuf_consume(length)
      end

      # Use Net::BufferedIO's buffer so read-ahead remains available to the body reader.
      def bounded_line_length(terminator, ignore_eof, remaining)
        offset = @rbuf_offset
        loop do
          index = @rbuf.index(terminator, offset)
          return index + terminator.bytesize - @rbuf_offset if index

          raise ResponseHeadersTooLargeError if rbuf_size >= remaining

          offset = @rbuf.bytesize
          rbuf_fill
        end
      rescue EOFError
        raise unless ignore_eof

        rbuf_size
      end
    end
    private_constant :BoundedHeaderReads

    module ProxyConnectHeaderReads
      def read_new(socket)
        if Thread.current[:bitflyer_proxy_connect]
          Thread.current[:bitflyer_proxy_connect] = nil
          socket.extend(BoundedHeaderReads)
          socket.header_bytes_remaining = MAX_RESPONSE_HEADER_BYTES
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
        @socket.extend(BoundedHeaderReads) unless @socket.is_a?(BoundedHeaderReads)
        @socket.header_bytes_remaining = MAX_RESPONSE_HEADER_BYTES
      end

      def transport_request(request, &on_response)
        # @type var read_body: ^(Net::HTTPResponse) -> void
        read_body = lambda do |response|
          @socket.header_bytes_remaining = nil
          on_response&.call(response)
        end
        super(request, &read_body)
      end
    end
    private_constant :Transport
  end
end
