# frozen_string_literal: true

require 'bitflyer/http/public'
require 'bitflyer/http/private'
require 'bitflyer/http/transport'
require 'uri'
require 'json'
require 'openssl'
require 'timeout'

module Bitflyer
  module HTTP
    BASE_URL = 'https://api.bitflyer.jp'
    MAX_RESPONSE_BODY_BYTES = 10 * 1024 * 1024
    MAX_RESPONSE_HEADER_BYTES = 64 * 1024
    MAX_RESPONSE_CHUNK_METADATA_BYTES = 64 * 1024
    REQUEST_TIMEOUT = 30
    GZIP_INPUT_BYTES = 256
    private_constant :REQUEST_TIMEOUT, :GZIP_INPUT_BYTES

    Response = Struct.new(:body)

    class InvalidHistoryIdError < TypeError; end

    class NullHistoryIdError < InvalidHistoryIdError; end

    module IdPagination
      DEFAULT_MAX_PAGES = 10

      def self.stream(before, max_pages, on_each: nil)
        validate_page_budget(max_pages)

        enumerator = Enumerator.new do |yielder|
          cursor = before
          max_pages.times do
            cursor = advance_page(yielder, cursor) { yield(cursor) }
            break unless cursor
          end
        end
        return enumerator unless on_each

        enumerator.each(&on_each)
        nil
      end

      def self.advance_page(yielder, cursor)
        page = yield
        raise TypeError, "Expected a bitFlyer history page to be an Array, got #{page.class}" unless page.is_a?(Array)
        return nil if page.empty?

        next_cursor = page.map { |entry| fetch_id(entry) }.min
        return nil if cursor && next_cursor >= cursor

        page.each { |entry| yielder << entry }
        next_cursor
      end
      private_class_method :advance_page

      def self.fetch_id(entry)
        id = entry.fetch('id')
        raise NullHistoryIdError, 'bitFlyer history page contains a null ID' if id.nil?
        return id if id.is_a?(Integer)

        raise InvalidHistoryIdError, "Expected a bitFlyer history ID to be an Integer, got #{id.class}"
      end
      private_class_method :fetch_id

      def self.validate_page_budget(max_pages)
        return if max_pages.is_a?(Integer) && max_pages >= 0

        raise ArgumentError, 'max_pages must be a non-negative integer'
      end
      private_class_method :validate_page_budget
    end
    private_constant :IdPagination

    class ResponseError < StandardError
      attr_reader :status, :body

      def initialize(status, body)
        @status = status
        @body = body
        super("bitFlyer API returned HTTP #{status}")
      end
    end

    class ResponseTooLargeError < StandardError
      def initialize
        super("bitFlyer API response body exceeds #{MAX_RESPONSE_BODY_BYTES} bytes")
      end
    end

    class ResponseHeadersTooLargeError < StandardError
      def initialize
        super("bitFlyer API response status and headers exceed #{MAX_RESPONSE_HEADER_BYTES} bytes")
      end
    end

    class ResponseChunkMetadataTooLargeError < StandardError
      def initialize
        super("bitFlyer API response chunk metadata exceeds #{MAX_RESPONSE_CHUNK_METADATA_BYTES} bytes")
      end
    end

    class RequestTimeoutError < Timeout::Error; end

    class Connection
      def initialize(key, secret)
        @key = key
        @secret = secret
        @uri = URI.parse(BASE_URL)
        @mutex = Mutex.new
        @http = nil
      end

      def close
        @mutex.synchronize { close_session }
      end

      def inspect = "#<#{self.class}>"

      def get(path, params = {})
        query = URI.encode_www_form(params.compact)
        full_path = query.empty? ? path : "#{path}?#{query}"
        request = Net::HTTP::Get.new(full_path, default_headers)
        execute(request)
      end

      def post(path, body = {})
        request = Net::HTTP::Post.new(path, default_headers.merge('Content-Type' => 'application/json'))
        request.body = JSON.generate(body.compact)
        execute(request)
      end

      private

      def default_headers
        { 'Accept' => 'application/json' }
      end

      def sign_request(request, path, body = '')
        key = @key
        secret = @secret
        return if key.nil? || secret.nil?

        timestamp = Time.now.to_i.to_s
        method = request.method.upcase
        text = timestamp + method + path + (body || '')
        signature = OpenSSL::HMAC.hexdigest(OpenSSL::Digest.new('sha256'), secret, text)
        request['ACCESS-KEY'] = key
        request['ACCESS-TIMESTAMP'] = timestamp
        request['ACCESS-SIGN'] = signature
      end

      def execute(request)
        response = Timeout.timeout(REQUEST_TIMEOUT, RequestTimeoutError, 'bitFlyer API request deadline exceeded') do
          @mutex.synchronize { send_request(request) }
        end
        status = response.code.to_i
        body = response.body
        raise ResponseError.new(status, body) unless (200...300).cover?(status)

        Response.new(parse_body(body))
      end

      def send_request(request)
        request_with_retry(request)
      rescue StandardError
        close_session
        raise
      end

      def request_with_retry(request)
        # Each attempt buffers its own body, so a failed GET can restart safely.
        retry_get = request.method == 'GET'
        begin
          http = (@http ||= Transport.start(
            @uri.host.to_s, @uri.port, use_ssl: true, keep_alive_timeout: 10, max_retries: 0, ignore_eof: false
          ))
          sign_request(request, request.path, request.body)
          http.request(request) { |response| response.body = read_response_body(response) }
        rescue Net::OpenTimeout, RequestTimeoutError
          raise
        rescue Timeout::Error, IOError, Errno::ECONNRESET, Errno::ECONNABORTED,
               Errno::EPIPE, Errno::ETIMEDOUT, OpenSSL::SSL::SSLError => e
          raise unless retry_get && (@http || e.is_a?(EOFError))

          retry_get = false
          retry
        end
      end

      def read_response_body(response)
        # @type var oversized: bool
        body = +''
        oversized = false
        result = each_response_chunk(response) do |chunk|
          if body.bytesize + chunk.bytesize > MAX_RESPONSE_BODY_BYTES
            oversized = true
            close_session
            break
          end
          body << chunk
        end
        body unless result.nil?
      ensure
        raise ResponseTooLargeError if oversized
      end

      def each_response_chunk(response, &)
        decode = Net::HTTP::HAVE_ZLIB && response.decode_content && !response['content-range']
        return response.read_body(&) unless decode

        encoding = response['content-encoding']&.downcase
        case encoding
        when 'gzip', 'x-gzip', 'deflate' then read_compressed_chunks(response, encoding, &)
        else response.read_body(&)
        end
      end

      def inflate_deflate_chunk(inflater, chunk)
        raise Zlib::DataError, 'Trailing bytes after deflate stream' if inflater.finished?

        end_offset = inflater.total_in + chunk.bytesize
        inflater.inflate(chunk) do |output|
          yield output
          nil
        end
        return unless inflater.finished? && inflater.total_in < end_offset

        raise Zlib::DataError, 'Trailing bytes after deflate stream'
      end

      def read_compressed_chunks(response, encoding, &block)
        inflater = Zlib::Inflate.new(32 + Zlib::MAX_WBITS)
        begin
          response.decode_content = false
          result = response.read_body do |chunk|
            if encoding == 'deflate'
              inflate_deflate_chunk(inflater, chunk, &block)
            else
              inflate_members(inflater, chunk, &block)
            end
          end
          inflater.finish if inflater.total_in.positive? && !inflater.finished?
          result
        ensure
          inflater.close
        end
      end

      def inflate_members(inflater, chunk)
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

      def close_session
        http = @http
        @http = nil
        http&.finish
      end

      def parse_body(body)
        return if body.nil?

        JSON.parse(body)
      rescue JSON::ParserError
        body
      end
    end
  end
end
