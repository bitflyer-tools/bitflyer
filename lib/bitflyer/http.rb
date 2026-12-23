# frozen_string_literal: true

require 'bitflyer/http/public'
require 'bitflyer/http/private'
require 'bitflyer/http/transport'
require 'bitflyer/http/content_decoder'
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
    private_constant :REQUEST_TIMEOUT

    Response = Struct.new(:body)

    class InvalidHistoryIdError < TypeError; end

    class NullHistoryIdError < InvalidHistoryIdError; end

    class HistoryIdRangeError < RangeError; end

    module IdPagination
      DEFAULT_MAX_PAGES = 10

      def self.stream(before, after, max_pages, on_each: nil)
        validate_page_budget(max_pages)

        enumerator = Enumerator.new do |yielder|
          cursor = before
          max_pages.times do
            break if cursor.is_a?(Integer) && after.is_a?(Integer) && cursor <= after + 1

            cursor = advance_page(yielder, cursor, after) { yield(cursor) }
            break unless cursor
          end
        end
        return enumerator unless on_each

        enumerator.each(&on_each)
        nil
      end

      def self.advance_page(yielder, cursor, after)
        page = yield
        next_cursor, highest_id = page_id_bounds(page)
        return nil unless next_cursor && highest_id
        return nil if cursor && next_cursor >= cursor

        validate_bounds(next_cursor, highest_id, cursor, after)
        page.each { |entry| yielder << entry }
        next_cursor
      end
      private_class_method :advance_page

      def self.page_id_bounds(page)
        raise TypeError, "Expected a bitFlyer history page to be an Array, got #{page.class}" unless page.is_a?(Array)

        page.map { |entry| fetch_id(entry) }.minmax
      end
      private_class_method :page_id_bounds

      def self.validate_bounds(lowest_id, highest_id, before, after)
        if before && highest_id >= before
          raise HistoryIdRangeError, 'bitFlyer history ID must be less than the before cursor'
        end
        return unless after && lowest_id <= after

        raise HistoryIdRangeError, 'bitFlyer history ID must be greater than the after bound'
      end
      private_class_method :validate_bounds

      def self.fetch_id(entry)
        id = entry.fetch('id') { raise InvalidHistoryIdError, 'bitFlyer history page contains a missing ID' }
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
      def initialize(key, secret, decimal_class: nil)
        @key = key
        @secret = secret
        @decimal_class = decimal_class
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
        result = ContentDecoder.each_response_chunk(response) do |chunk|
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

      def close_session
        http = @http
        @http = nil
        http&.finish
      end

      def parse_body(body)
        return if body.nil?
        return body if body.include?('/') && slash_outside_string?(body)

        utf8_body = body.dup.force_encoding(Encoding::UTF_8)
        return body unless utf8_body.valid_encoding?

        JSON.parse(utf8_body, decimal_class: @decimal_class)
      rescue JSON::ParserError
        body
      end

      # Some JSON parsers accept comments, but JSON only allows slashes inside strings.
      def slash_outside_string?(body)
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
    end
  end
end
