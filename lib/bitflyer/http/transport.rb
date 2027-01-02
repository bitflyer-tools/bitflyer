# frozen_string_literal: true

require 'net/http'
require 'resolv'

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
        validate_header_line(line) if line_limit_error == ResponseHeadersTooLargeError
        self.line_bytes_remaining = remaining - line.bytesize
        line
      end

      private

      def validate_header_line(line)
        return if ["\r\n", "\n"].include?(line)

        raise Net::HTTPBadResponse, 'Whitespace-only response header line' if line.match?(/\A\s+\z/)
      end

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

    class BoundedBufferedIO < Net::BufferedIO
      include BoundedResponseLineReads
    end
    private_constant :BoundedBufferedIO

    module StrictChunkFraming
      TOKEN = /[!#$%&'*+\-.^_`|~0-9A-Za-z]++/
      QUOTED_STRING = /"(?:[\t\x20\x21\x23-\x5b\x5d-\x7e\x80-\xff]|\\[\t\x20-\x7e\x80-\xff])*+"/n
      EXTENSION = /[ \t]*+;[ \t]*+#{TOKEN}(?:[ \t]*+=[ \t]*+(?:#{TOKEN}|#{QUOTED_STRING}))?/n
      CHUNK_SIZE_LINE = /\A([0-9a-fA-F]++)(?:#{EXTENSION})*+\r\n\z/n

      private

      # Net::HTTP supplies the destination and the raw or inflating body reader.
      def read_chunked(dest, chunk_data_io)
        loop do
          size = read_chunk_size
          break if size.zero?

          chunk_data_io.read(size, dest)
          raise Net::HTTPBadResponse, 'Invalid chunk data terminator' unless @socket.read(2) == "\r\n"
        end
        loop { break if read_chunk_line == "\r\n" }
      end

      def read_chunk_size
        hex = CHUNK_SIZE_LINE.match(read_chunk_line)&.[](1)
        raise Net::HTTPBadResponse, 'Invalid chunk size line' unless hex

        hex.hex
      end

      def read_chunk_line
        line = @socket.readuntil("\n")
        raise Net::HTTPBadResponse, 'Invalid chunk metadata line ending' unless line.end_with?("\r\n")

        line
      end
    end
    private_constant :StrictChunkFraming

    class Transport < Net::HTTP
      private

      def connect
        https_proxy = proxy_from_env? && proxy_uri&.scheme == 'https'
        raise ArgumentError, 'HTTPS proxies are not supported' if https_proxy || @proxy_use_ssl

        return super unless use_ssl? && proxy?

        connect_via_proxy
      end

      # Net::HTTP builds its CONNECT buffer inside connect without a socket hook.
      def connect_via_proxy
        tcp = open_proxy_socket
        tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        negotiate_proxy_tunnel(tcp)
        tls = open_origin_tls(tcp)
        @socket = buffered_socket(tls)
        @last_communicated = nil
        on_connect
      rescue StandardError
        (tls || tcp)&.close
        raise
      end

      def open_proxy_socket
        host = proxy_address
        port = proxy_port
        raise ArgumentError, 'Missing proxy address or port' unless host && port

        debug "opening connection to #{host}:#{port}..."
        Timeout.timeout(open_timeout, Net::OpenTimeout) { TCPSocket.new(host, port, local_host, local_port) }
      rescue StandardError => e
        raise e, "Failed to open TCP connection to #{proxy_address}:#{proxy_port} (#{e.message})"
      end

      def negotiate_proxy_tunnel(tcp)
        socket = buffered_socket(tcp)
        socket.line_limit_error = ResponseHeadersTooLargeError
        socket.line_bytes_remaining = MAX_RESPONSE_HEADER_BYTES
        socket.write(connect_request)
        loop do
          response = Net::HTTPResponse.read_new(socket)
          break response.value unless response.is_a?(Net::HTTPInformation)
        end
      end

      def connect_request
        request = "CONNECT #{conn_address}:#{port} HTTP/#{HTTPVersion}\r\nHost: #{address}:#{port}\r\n"
        if proxy_user
          credential = ["#{proxy_user}:#{proxy_pass}"].pack('m0')
          request << "Proxy-Authorization: Basic #{credential}\r\n"
        end
        request << "\r\n"
      end

      def open_origin_tls(tcp)
        context = proxy_origin_ssl_context
        verify_hostname = context.verify_hostname
        ip_address = Resolv::IPv4::Regex.match?(address) || Resolv::IPv6::Regex.match?(address)
        context.verify_hostname = false if ip_address
        tls = OpenSSL::SSL::SSLSocket.new(tcp, context)
        tls.sync_close = true
        tls.hostname = address unless ip_address
        session = reusable_ssl_session
        tls.session = session if session
        ssl_socket_connect(tls, open_timeout)
        tls.post_connection_check(address) if context.verify_mode != OpenSSL::SSL::VERIFY_NONE && verify_hostname
        tls
      end

      def proxy_origin_ssl_context
        context = OpenSSL::SSL::SSLContext.new
        parameters = SSL_ATTRIBUTES.to_h { |attribute| [attribute, instance_variable_get("@#{attribute}")] }
        context.set_params(parameters.compact)
        unless context.session_cache_mode.nil?
          context.session_cache_mode = OpenSSL::SSL::SSLContext::SESSION_CACHE_CLIENT |
                                       OpenSSL::SSL::SSLContext::SESSION_CACHE_NO_INTERNAL_STORE
        end
        if context.respond_to?(:session_new_cb)
          # OpenSSL passes the socket and session as an array to this callback.
          context.session_new_cb = proc { |_, session| @ssl_session = session } # steep:ignore
        end
        context
      end

      def reusable_ssl_session
        session = @ssl_session
        return unless session && Process.clock_gettime(Process::CLOCK_REALTIME) < session.time.to_f + session.timeout

        session
      end

      def buffered_socket(stream)
        BoundedBufferedIO.new(
          stream, read_timeout: read_timeout, write_timeout: write_timeout,
                  continue_timeout: continue_timeout, debug_output: @debug_output
        )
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
          if (coding = response['Transfer-Encoding'])
            raise Net::HTTPBadResponse, 'Unsupported Transfer-Encoding' unless /\A[ \t]*chunked[ \t]*\z/i.match?(coding)

            @socket.line_bytes_remaining = MAX_RESPONSE_CHUNK_METADATA_BYTES
            response.extend(StrictChunkFraming)
          else
            @socket.line_bytes_remaining = nil
            normalize_content_length(response)
          end
          on_response&.call(response)
        end
        super(request, &read_body)
      end

      def normalize_content_length(response)
        header = response['Content-Length']
        return unless header

        lengths = header.split(',', -1)
        unless lengths.any? && lengths.all?(/\A[ \t]*[0-9]+[ \t]*\z/)
          raise Net::HTTPBadResponse, 'Invalid Content-Length'
        end

        raise Net::HTTPBadResponse, 'Conflicting Content-Length values' unless lengths.uniq(&:to_i).one?

        # Net::HTTP compares repeated lengths as strings, including leading zeros.
        response['Content-Length'] = lengths.fetch(0).strip if lengths.size > 1
      end
    end
    private_constant :Transport
  end
end
