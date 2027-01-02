# frozen_string_literal: true

require 'spec_helper'
require 'io/wait'
require 'socket'
require 'timeout'
require 'stringio'
require 'zlib'

describe 'HTTPS connection reuse' do
  let(:client) { Bitflyer.http_public_client }
  let(:hostname) { 'localhost' }
  let(:listener) { TCPServer.new('127.0.0.1', 0) }
  let(:context) { ssl_context }
  let(:server) { OpenSSL::SSL::SSLServer.new(listener, context) }
  let(:cert_store) { OpenSSL::X509::Store.new.tap { |store| store.add_cert(context.cert) } }

  before do
    stub_const('Bitflyer::HTTP::BASE_URL', "https://#{hostname}:#{listener.addr[1]}")
    allow(Bitflyer::HTTP.const_get(:Transport)).to receive(:start).and_wrap_original do |start, *args, **options|
      start.call(*args, **options, cert_store: cert_store, open_timeout: 5, read_timeout: 5)
    end
  end

  after do
    client.close
    listener.close
    @server_thread&.kill
    @server_thread&.join
  end

  it 'reuses the connection after 10 idle seconds and reconnects after a longer gap' do
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }

    serve do
      closed = with_socket do |socket|
        2.times { respond(socket) }
        socket.gets
      end
      with_socket { |socket| respond(socket) }
      closed
    end

    expect(client.ticker).to eq('status' => 'ok')
    now += 10
    expect(client.ticker).to eq('status' => 'ok')
    now += 11
    expect(client.ticker).to eq('status' => 'ok')
    expect(server_result).to be_nil
  end

  it 'reuses one connection across concurrent requests, then closes it on demand' do
    serve do
      with_socket do |socket|
        3.times { respond(socket) }
        socket.gets
      end
    end

    expect(client.ticker).to eq('status' => 'ok')
    requests = Array.new(2) { Thread.new { client.ticker } }
    expect(requests.map(&:value)).to eq([{ 'status' => 'ok' }] * 2)
    2.times { client.close }
    expect(server_result).to be_nil
  end

  it 'reconnects after the server closes an idle connection' do
    closed = Queue.new
    serve do
      with_socket { |socket| respond(socket) }
      closed << true
      with_socket { |socket| respond(socket) }
    end

    expect(client.ticker).to eq('status' => 'ok')
    Timeout.timeout(5) { closed.pop }
    expect(client.ticker).to eq('status' => 'ok')
    server_result
  end

  it 'reuses the connection after an HTTP error response' do
    serve do
      with_socket do |socket|
        read_request(socket)
        socket.write("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n")
        respond(socket)
      end
    end

    expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseError) { |error|
      expect(error).to have_attributes(status: 503, body: '')
    }
    expect(client.ticker).to eq('status' => 'ok')
    server_result
  end

  shared_examples 'partial history responses' do |method|
    it "rejects a partial empty array in #{method}" do
      serve do
        with_socket do |socket|
          read_request(socket)
          socket.write("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 18-19/22\r\nContent-Length: 2\r\n\r\n[]")
        end
      end

      expect { client.public_send(method).to_a }.to raise_error(Bitflyer::HTTP::ResponseError) { |error|
        expect(error).to have_attributes(status: 206, body: '[]')
      }
      server_result
    end
  end

  include_examples 'partial history responses', :each_execution

  it 'retries a GET after incomplete response headers and accepts a complete empty response' do
    serve do
      interrupted_request = with_socket { |socket| respond_incompletely(socket, 'headers') }
      retried_request = with_socket do |socket|
        request_line = read_request(socket)
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        request_line
      end
      [interrupted_request, retried_request]
    end

    expect(client.markets).to eq('')
    expect(server_result).to eq(['GET /v1/markets HTTP/1.1'] * 2)
  end

  it 'retries a GET after the server closes during the response body' do
    serve do
      interrupted_request = with_socket { |socket| respond_incompletely(socket) }
      retried_request = with_socket { |socket| respond(socket) }
      [interrupted_request, retried_request]
    end

    expect(client.health).to eq('status' => 'ok')
    expect(server_result).to eq(['GET /v1/gethealth HTTP/1.1'] * 2)
  end

  { 'chunked' => 'a chunked response body', 'Content-Length' => 'a Content-Length response body',
    'trailers' => 'the chunk trailer section',
    'headers' => 'the response headers' }.each do |framing, interrupted_part|
    it "stops after one retry when the server closes during #{interrupted_part}" do
      serve do
        interrupted_requests = Array.new(2) do
          with_socket { |socket| respond_incompletely(socket, framing) }
        end
        next_request = with_socket { |socket| respond(socket) }
        interrupted_requests + [next_request]
      end

      expect { client.health }.to raise_error(EOFError)
      expect(client.ticker).to eq('status' => 'ok')
      attempts = ['GET /v1/gethealth HTTP/1.1'] * 2
      expect(server_result).to eq(attempts + ['GET /v1/ticker?product_code=BTC_JPY HTTP/1.1'])
    end
  end

  context 'with a request deadline' do
    before { stub_const('Bitflyer::HTTP::REQUEST_TIMEOUT', 0.75) }

    it 'closes a response that keeps making read progress and allows a fresh connection' do
      serve do
        chunks_sent = with_socket do |socket|
          read_request(socket)
          socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
          30.times do |index|
            break index if socket.to_io.wait_readable(0.05) && socket.gets.nil?

            socket.write("1\r\na\r\n")
          end
        end
        with_socket { |socket| respond(socket) }
        chunks_sent
      end

      expect { client.health }.to raise_error(Bitflyer::HTTP::RequestTimeoutError)
      expect(client.ticker).to eq('status' => 'ok')
      expect(server_result).to be_between(2, 29)
    end

    it 'uses the original deadline after retrying an interrupted GET' do
      serve do
        first_request = with_socket do |socket|
          request_line = respond_incompletely(socket)
          sleep 0.45
          request_line
        end
        retry_request = with_socket do |socket|
          request_line = read_request(socket)
          if socket.to_io.wait_readable(0.45)
            socket.gets
          else
            socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
          end
          request_line
        end
        [first_request, retry_request]
      end

      expect { client.health }.to raise_error(Bitflyer::HTTP::RequestTimeoutError)
      expect(server_result).to eq(['GET /v1/gethealth HTTP/1.1'] * 2)
    end
  end

  context 'with a proxy from the environment' do
    let(:hostname) { 'origin.invalid' }
    let(:limit) { 64 * 1024 }
    let(:connect_status) { "HTTP/1.1 200 Connection Established\r\n" }
    let(:connect_line) { "CONNECT #{hostname}:#{listener.addr[1]} HTTP/1.1" }
    let(:transport) { Bitflyer::HTTP.const_get(:Transport) }
    let(:early_hints) { "HTTP/1.1 103 Early Hints\r\nLink: </hint>; rel=preload\r\n\r\n" }
    let(:proxy_url) { "http://127.0.0.1:#{listener.addr[1]}" }

    before do
      allow(IPSocket).to receive(:getaddress).and_call_original
      allow(IPSocket).to receive(:getaddress).with(hostname).and_raise(SocketError)
    end

    around do |example|
      proxy_env = { 'http_proxy' => proxy_url, 'no_proxy' => '', 'NO_PROXY' => '', 'REQUEST_METHOD' => nil }
      previous = ENV.to_h.slice(*proxy_env.keys)
      ENV.update(proxy_env)
      example.run
    ensure
      proxy_env.each_key { |key| ENV[key] = previous[key] }
    end

    context 'when the proxy URL uses HTTPS and includes credentials' do
      let(:proxy_url) { "https://proxy-user:proxy-password@127.0.0.1:#{listener.addr[1]}" }

      it 'rejects the proxy before a connection can carry CONNECT or credentials' do
        expect { client.ticker }.to raise_error(ArgumentError, 'HTTPS proxies are not supported')
        expect(listener.wait_readable(0)).to be_nil
      end
    end

    it 'reports the proxy endpoint when the TCP connection is refused' do
      port = listener.addr[1]
      allow(TCPSocket).to receive(:new).with('127.0.0.1', port, nil, nil).and_raise(Errno::ECONNREFUSED)

      expect { client.ticker }.to raise_error(
        Errno::ECONNREFUSED, /Failed to open TCP connection to 127\.0\.0\.1:#{port}\b/
      )
    end

    it 'resumes the origin TLS session through a new CONNECT tunnel' do
      context.max_version = OpenSSL::SSL::TLS1_2_VERSION
      serve do
        Array.new(2) do
          with_socket(listener) do |socket|
            request = read_request(socket)
            socket.write("#{connect_status}\r\n")
            tls = OpenSSL::SSL::SSLSocket.new(socket, context)
            tls.accept
            origin_request = read_request(tls)
            tls.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}")
            [request, origin_request, tls.session_reused?]
          ensure
            tls&.close
          end
        end
      end

      2.times { expect(client.markets).to eq({}) }
      requests = [
        [connect_line, 'GET /v1/markets HTTP/1.1', false],
        [connect_line, 'GET /v1/markets HTTP/1.1', true]
      ]
      expect(server_result).to eq(requests)
    end

    it 'retries a GET after incomplete CONNECT headers and reads the origin response' do
      serve do
        first_connect = respond_with_incomplete_connect_headers
        with_socket(listener) do |socket|
          second_connect = read_request(socket)
          socket.write("#{connect_status}\r\n")
          tls = OpenSSL::SSL::SSLSocket.new(socket, context)
          tls.accept
          [first_connect, second_connect, respond(tls)]
        ensure
          tls&.close
        end
      end

      expect(client.markets).to eq('status' => 'ok')
      expect(server_result).to eq([connect_line, connect_line, 'GET /v1/markets HTTP/1.1'])
    end

    it 'raises EOFError after two incomplete CONNECT responses for a GET' do
      serve { Array.new(2) { respond_with_incomplete_connect_headers } }

      expect { client.markets }.to raise_error(EOFError)
      expect(transport).to have_received(:start).twice
      expect(server_result).to eq([connect_line, connect_line])
    end

    it 'uses the original deadline while retrying CONNECT' do
      cert_store
      stub_const('Bitflyer::HTTP::REQUEST_TIMEOUT', 0.75)
      allow(Timeout).to receive(:timeout).and_call_original
      serve do
        first_connect = respond_with_incomplete_connect_headers
        second_connect = respond_with_incomplete_connect_headers { |socket| socket.wait_readable(2) }
        [first_connect, second_connect]
      end

      expect { client.markets }.to raise_error(Bitflyer::HTTP::RequestTimeoutError)
      expect(server_result).to eq([connect_line, connect_line])
      expect(Timeout).to have_received(:timeout)
        .with(0.75, Bitflyer::HTTP::RequestTimeoutError, 'bitFlyer API request deadline exceeded').once
    end

    it 'raises EOFError after one incomplete CONNECT response for a POST' do
      private_client = Bitflyer.http_private_client('key', 'secret')
      serve { respond_with_incomplete_connect_headers }

      expect { private_client.cancel_all_child_orders }.to raise_error(EOFError)
      expect(transport).to have_received(:start).once
      expect(server_result).to eq(connect_line)
    ensure
      private_client&.close
    end

    def respond_with_incomplete_connect_headers
      with_socket(listener) do |socket|
        request = read_request(socket)
        socket.write("#{connect_status}X-Partial: header\r\n")
        yield socket if block_given?
        request
      end
    end

    it 'reports a proxy gateway error when the origin cannot be resolved locally' do
      serve do
        with_socket(listener) do |socket|
          request = read_request(socket)
          socket.write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
          request
        end
      end

      expect { client.markets }.to raise_error(Net::HTTPFatalError, /502.*Bad Gateway/) do |error|
        expect(error.response).to be_a(Net::HTTPBadGateway)
      end
      expect(server_result).to eq(connect_line)
    end

    it 'reports a proxy authentication challenge and closes the proxy socket before TLS' do
      serve do
        with_socket(listener) do |socket|
          request = read_request(socket)
          socket.write("HTTP/1.1 407 Proxy Authentication Required\r\n" \
                       "Proxy-Authenticate: Basic realm=\"test\"\r\nContent-Length: 0\r\n\r\n")
          [request, read_after_connect_response(socket)]
        end
      end

      expect { client.ticker }.to raise_error(Net::HTTPClientException, /407.*Proxy Authentication Required/) do |error|
        expect(error.response).to be_a(Net::HTTPProxyAuthenticationRequired)
        expect(error.response.code).to eq('407')
      end
      expect(server_result).to eq(["CONNECT #{hostname}:#{listener.addr[1]} HTTP/1.1", nil])
    end

    context 'with credentials in the proxy URL' do
      let(:proxy_url) { "http://proxy-user:p%40ss@127.0.0.1:#{listener.addr[1]}" }

      it 'sends Basic credentials on CONNECT and omits them from the origin request' do
        serve do
          with_socket(listener) do |socket|
            connect_request = socket.readline("\r\n\r\n")
            socket.write("#{connect_status}\r\n")
            tls = OpenSSL::SSL::SSLSocket.new(socket, context)
            tls.accept
            origin_request = tls.readline("\r\n\r\n")
            tls.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
            [connect_request, origin_request]
          ensure
            tls&.close
          end
        end

        expect(client.ticker).to eq({})
        connect_request, origin_request = server_result
        credential = ['proxy-user:p@ss'].pack('m0')
        expect(connect_request).to start_with("CONNECT #{hostname}:#{listener.addr[1]} HTTP/1.1\r\n")
        expect(connect_request.lines).to include("Proxy-Authorization: Basic #{credential}\r\n")
        expect(origin_request).to start_with("GET /v1/ticker?product_code=BTC_JPY HTTP/1.1\r\n")
        expect(origin_request).not_to match(/^Proxy-Authorization:/i)
      end
    end

    {
      'status line' => ->(limit, _) { 'HTTP/1.1 200 '.ljust(limit + 1, 'a') },
      'aggregate headers' => ->(limit, status) { status + ("X-Padding: value\r\n" * ((limit / 18) + 1)) }
    }.each do |kind, response_prefix|
      it "closes the proxy socket before receiving the rest of the oversized CONNECT #{kind} or starting TLS" do
        serve do
          with_socket(listener) do |socket|
            request = read_request(socket)
            socket.write(response_prefix.call(limit, connect_status))
            [request, read_after_connect_response(socket)]
          end
        end

        expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
        expect(server_result).to eq(["CONNECT #{hostname}:#{listener.addr[1]} HTTP/1.1", nil])
      end
    end

    it 'tunnels after multiple informational replies at the CONNECT limit and uses a separate origin limit' do
      informational = "HTTP/1.1 100 Continue\r\n\r\n#{early_hints}"
      serve do
        with_socket(listener) do |socket|
          read_request(socket)
          socket.write(informational + padded_headers(connect_status, limit - informational.bytesize))
          tls = OpenSSL::SSL::SSLSocket.new(socket, context)
          tls.accept
          read_request(tls)
          tls.write("#{padded_headers("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n", limit)}{}")
          read_request(tls)
          tls.write(padded_headers("HTTP/1.1 200 OK\r\n", limit + 1))
        ensure
          tls&.close
        end
      end

      expect(client.ticker).to eq({})
      expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
      server_result
    end

    it 'rejects a whitespace-only CONNECT header line and closes the proxy socket before TLS' do
      serve do
        with_socket(listener) do |socket|
          read_request(socket)
          socket.write("#{connect_status}X-Test: value\r\n \t\r\n\r\n")
          read_after_connect_response(socket)
        end
      end

      expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
      expect(server_result).to be_nil
    end

    it 'raises the final CONNECT error and closes the proxy socket before starting TLS' do
      serve do
        with_socket(listener) do |socket|
          read_request(socket)
          socket.write("#{early_hints}HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n")
          read_after_connect_response(socket)
        end
      end

      expect { client.ticker }.to raise_error(Net::HTTPClientException) { |error|
        expect(error.response.code).to eq('407')
      }
      expect(server_result).to be_nil
    end

    it 'closes the proxy socket when informational and final CONNECT headers together exceed the limit' do
      serve do
        with_socket(listener) do |socket|
          read_request(socket)
          socket.write(early_hints + padded_headers(connect_status, limit - early_hints.bytesize + 1))
          read_after_connect_response(socket)
        end
      end

      expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
      expect(server_result).to be_nil
    end
  end

  context 'with a response header limit' do
    let(:limit) { 64 * 1024 }

    {
      'oversized status line' => ->(limit) { "HTTP/1.1 200 #{'a' * limit}" },
      'oversized header line' => ->(limit) { "HTTP/1.1 200 OK\r\nX-Padding: #{'a' * limit}" },
      'oversized collection of headers' => lambda { |limit|
        padding = "X-Padding: value\r\n" * ((limit / 18) + 1)
        "HTTP/1.1 200 OK\r\n#{padding}"
      },
      'unterminated header at the byte limit' => ->(limit) { "HTTP/1.1 200 OK\r\nX-Padding: ".ljust(limit, 'a') }
    }.each do |kind, prefix|
      it "rejects the #{kind} before the headers end and reconnects" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            socket.write(prefix.call(limit))
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end

    it 'accepts exactly the byte limit including informational headers and reads the chunked body' do
      status = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Padding: "
      ending = "\r\n\r\n"
      padding = 'a' * (limit - status.bytesize - ending.bytesize)
      serve do
        with_socket do |socket|
          read_request(socket)
          socket.write("#{status}#{padding}")
          socket.write("#{ending}2\r\n{}\r\n0\r\nX-Trailer: value\r\n\r\n")
          respond(socket)
        end
      end

      expect(client.ticker).to eq({})
      expect(client.ticker).to eq('status' => 'ok')
      server_result
    end

    it 'rejects a final header terminator one byte over the aggregate limit' do
      status = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-Padding: "
      ending = "\r\n\r\n"
      padding = 'a' * (limit + 1 - status.bytesize - ending.bytesize)
      serve do
        with_socket do |socket|
          read_request(socket)
          socket.write("#{status}#{padding}#{ending}{}")
        end
      end

      expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseHeadersTooLargeError)
      server_result
    end
  end

  context 'with a response chunk metadata limit' do
    let(:limit) { 128 }
    let(:chunked_headers) { "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" }

    before { stub_const('Bitflyer::HTTP::MAX_RESPONSE_CHUNK_METADATA_BYTES', limit) }

    {
      'chunk-size line with an extension' => ->(limit) { "0;pad=#{'a' * limit}" },
      'trailer section' => lambda { |limit|
        trailers = "X-Trailer: yes\r\n" * ((limit / 16) + 1)
        "0\r\n#{trailers}"
      }
    }.each do |kind, prefix|
      it "rejects an oversized #{kind} before the metadata ends and reconnects" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            socket.write(chunked_headers + prefix.call(limit))
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseChunkMetadataTooLargeError)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end

    it 'accepts the exact shared limit and resets it on the same connection' do
      size_line = "2;key=value\r\n"
      trailer = 'X-Trailer: '
      ending = "\r\n\r\n"
      trailer += 'a' * (limit - size_line.bytesize - "0\r\n".bytesize - trailer.bytesize - ending.bytesize)
      response = "#{chunked_headers}#{size_line}{}\r\n0\r\n#{trailer}#{ending}"

      serve do
        with_socket do |socket|
          2.times do
            read_request(socket)
            socket.write(response)
          end
        end
      end

      2.times { expect(client.ticker).to eq({}) }
      server_result
    end
  end

  it 'rejects a whitespace-only header line and accepts valid header whitespace on a fresh connection' do
    serve do
      disconnected = with_socket do |socket|
        read_request(socket)
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n \t\r\nX-Test: something\r\n\r\n{}")
        socket.gets
      end
      with_socket do |socket|
        read_request(socket)
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: \t2 \t\r\nX-Test: \t\r\n\r\n{}")
      end
      disconnected
    end

    expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
    expect(client.ticker).to eq({})
    expect(server_result).to be_nil
  end

  context 'with fixed-length response framing' do
    ["2\r\nContent-Length: 8", '2, 8', '9, 2', '-2', '2x', '2,', ''].each do |length|
      it "rejects Content-Length #{length.inspect} and opens a fresh connection on the next request" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{length}\r\n\r\n{}123456")
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end

    ["2\r\nContent-Length: 02,\t2", '002, 2'].each do |length|
      it "accepts equivalent lengths #{length.inspect} on a reusable connection" do
        serve do
          with_socket do |socket|
            read_request(socket)
            socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{length}\r\n\r\n{}")
            respond(socket)
          end
        end

        expect(client.ticker).to eq({})
        expect(client.ticker).to eq('status' => 'ok')
        server_result
      end
    end
  end

  context 'with unsupported transfer codings' do
    ['gzip, chunked', 'chunked, gzip', 'chunked, chunked', "chunked\r\nTransfer-Encoding: chunked",
     'gzip', 'chunked;foo=bar', ''].each do |coding|
      it "rejects Transfer-Encoding #{coding.inspect} and opens a fresh connection on the next request" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            body = coding.include?('chunked') ? "\r\n2\r\n{}\r\n0\r\n\r\n" : "Content-Length: 2\r\n\r\n{}"
            socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: #{coding}\r\n#{body}")
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end
  end

  context 'with chunked response framing' do
    [false, true].each do |gzip|
      context "with #{gzip ? 'gzip' : 'plain'} content" do
        let(:chunk) { gzip ? Zlib.gzip('{}') : '{}' }
        let(:size) { chunk.bytesize.to_s(16) }
        let(:headers) do
          encoding = "Content-Encoding: gzip\r\n" if gzip
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n#{encoding}\r\n"
        end

        {
          'a prefixed chunk size' => ->(size, chunk) { " #{size}\r\n#{chunk}\r\n0\r\n\r\n" },
          'an invalid chunk extension' => ->(size, chunk) { "#{size};x=\r\n#{chunk}\r\n0\r\n\r\n" },
          'a bare LF after the chunk size' => ->(size, chunk) { "#{size}\n#{chunk}\r\n0\r\n\r\n" },
          'an invalid chunk data terminator' => ->(size, chunk) { "#{size}\r\n#{chunk}\r\r0\r\n\r\n" },
          'a malformed final chunk size' => ->(size, chunk) { "#{size}\r\n#{chunk}\r\n+0\r\n\r\n" }
        }.each do |description, payload|
          it "rejects #{description} and opens a fresh connection on the next request" do
            serve do
              disconnected = with_socket do |socket|
                read_request(socket)
                socket.write(headers + payload.call(size, chunk))
                socket.gets
              end
              with_socket { |socket| respond(socket) }
              disconnected
            end

            expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
            expect(client.ticker).to eq('status' => 'ok')
            expect(server_result).to be_nil
          end
        end

        it 'accepts extensions and trailers on a reusable connection' do
          serve do
            with_socket do |socket|
              read_request(socket)
              payload = "#{size} ; flag; key = \"a\\\";b\"\r\n#{chunk}\r\n00;end\r\nX-Trailer: yes\r\n\r\n"
              socket.write(headers + payload)
              respond(socket)
            end
          end

          expect(client.ticker).to eq({})
          expect(client.ticker).to eq('status' => 'ok')
          server_result
        end
      end
    end
  end

  context 'with unsupported content encodings' do
    ['gzip, deflate', "gzip\r\nContent-Encoding: gzip", 'br', 'gzip,', '',
     "gzip\r\nContent-Range: bytes 0-1/2"].each do |encoding|
      it "rejects #{encoding.inspect} and opens a fresh connection on the next request" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: #{encoding}\r\nContent-Length: 2\r\n\r\n{}")
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Net::HTTPBadResponse)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end
  end

  it 'accepts an explicit identity content encoding' do
    serve_encoded_response('identity', "Content-Length: 2\r\n\r\n{}")
    expect(client.ticker).to eq({})
  end

  %w[gzip x-gzip deflate].each do |encoding|
    context "with an empty #{encoding} response" do
      it 'rejects a missing fixed-length stream' do
        serve_encoded_response(encoding, "Content-Length: 0\r\n\r\n")
        expect { client.ticker }.to raise_error(Zlib::BufError)
      end

      it 'rejects a missing chunked stream' do
        serve_encoded_response(encoding, "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        expect { client.ticker }.to raise_error(Zlib::BufError)
      end

      it 'decodes a complete stream with empty content' do
        compressed = encoding == 'deflate' ? Zlib.deflate('') : Zlib.gzip('')
        serve_encoded_response(encoding, "Content-Length: #{compressed.bytesize}\r\n\r\n#{compressed}")
        expect(client.ticker).to eq('')
      end

      it 'skips decompression when the response has no body' do
        serve_encoded_response(encoding, "\r\n", '204 No Content')
        expect(client.ticker).to be_nil
      end
    end
  end

  context 'with concatenated gzip members' do
    let(:markets) { [{ 'product_code' => 'BTC_JPY' }, { 'product_code' => 'ETH_JPY' }] }
    let(:first_member) { Zlib.gzip('[{"product_code":"BTC_JPY"},') }
    let(:second_member) { Zlib.gzip('{"product_code":"ETH_JPY"}]') }

    it 'parses JSON spanning multiple members in a content-length response' do
      serve { with_socket { |socket| respond_with_gzip(socket, first_member + second_member) } }

      expect(client.markets).to eq(markets)
      server_result
    end

    it 'parses JSON after hundreds of empty members in one read' do
      compressed = first_member + (Zlib.gzip('') * 800) + second_member
      serve { with_socket { |socket| respond_with_gzip(socket, compressed) } }

      expect(client.markets).to eq(markets)
      server_result
    end

    it 'parses JSON when the member header, payload, and trailer span HTTP chunks' do
      chunks = [first_member + second_member.byteslice(0, 1)] + second_member.byteslice(1..).bytes.map(&:chr)
      serve do
        with_socket do |socket|
          read_request(socket)
          socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n")
          chunks.each { |chunk| socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n") }
          socket.write("0\r\n\r\n")
        end
      end

      expect(client.markets).to eq(markets)
      server_result
    end

    it 'raises for a truncated final gzip member and opens a fresh connection on the next request' do
      truncated_member = second_member.byteslice(0...-1)
      serve do
        closed = with_socket do |socket|
          respond_with_gzip(socket, first_member + truncated_member)
          socket.gets.nil?
        end
        with_socket { |socket| respond_with_gzip(socket, first_member + second_member) }
        closed
      end

      expect { client.markets }.to raise_error(Zlib::BufError)
      expect(client.markets).to eq(markets)
      expect(server_result).to be(true)
    end

    it 'rejects members that individually fit but together exceed 10 MiB' do
      member = Zlib.gzip('a' * ((5 * 1024 * 1024) + 1))
      serve { with_socket { |socket| respond_with_gzip(socket, member + member) } }

      expect { client.markets }.to raise_error(Bitflyer::HTTP::ResponseTooLargeError)
      server_result
    end
  end

  context 'with a deflate response' do
    let(:compressed) { Zlib.deflate('{"status":"ok"}') }

    it 'parses JSON when the stream spans HTTP chunks' do
      chunks = compressed.bytes.map(&:chr)
      serve do
        with_socket do |socket|
          write_deflate_chunks(socket, chunks)
          socket.write("0\r\n\r\n")
        end
      end

      expect(client.ticker).to eq('status' => 'ok')
      server_result
    end

    [false, true].each do |separate_chunk|
      it "rejects trailing bytes in #{separate_chunk ? 'a later' : 'the same'} read and reconnects" do
        chunks = separate_chunk ? [compressed, 'trailing'] : ["#{compressed}trailing"]
        serve do
          disconnected = with_socket do |socket|
            write_deflate_chunks(socket, chunks)
            socket.gets.nil?
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Zlib::DataError, 'Trailing bytes after deflate stream')
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be(true)
      end
    end

    it 'rejects a truncated stream' do
      serve do
        with_socket do |socket|
          write_deflate_chunks(socket, [compressed.byteslice(0...-1)])
          socket.write("0\r\n\r\n")
        end
      end

      expect { client.ticker }.to raise_error(Zlib::BufError)
      server_result
    end
  end

  context 'with a response body limit' do
    let(:limit) { 32 * 1024 }

    before { stub_const('Bitflyer::HTTP::MAX_RESPONSE_BODY_BYTES', limit) }

    it 'rejects deflate output above the decoded byte limit' do
      serve do
        with_socket { |socket| write_deflate_chunks(socket, [Zlib.deflate('a' * (limit + 1))]) }
      end

      expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseTooLargeError)
      server_result
    end

    ['200 OK', '503 Service Unavailable'].product(%i[chunked gzip]).each do |status, encoding|
      it "rejects an unfinished #{encoding} response with status #{status} and reconnects" do
        serve do
          disconnected = with_socket do |socket|
            read_request(socket)
            socket.write(oversized_response_prefix(status, encoding))
            socket.gets
          end
          with_socket { |socket| respond(socket) }
          disconnected
        end

        expect { client.ticker }.to raise_error(Bitflyer::HTTP::ResponseTooLargeError)
        expect(client.ticker).to eq('status' => 'ok')
        expect(server_result).to be_nil
      end
    end

    it 'returns decoded text from multiple members exactly at the byte limit' do
      half_body = ('é' * (limit / 4)).b
      member = Zlib.gzip(half_body)
      serve { with_socket { |socket| respond_with_gzip(socket, member * 2) } }

      expect(client.health).to eq(half_body * 2)
      server_result
    end
  end

  context 'with a private client' do
    let(:client) { Bitflyer.http_private_client('key', 'secret') }

    include_examples 'partial history responses', :each_execution
    include_examples 'partial history responses', :each_balance_history

    { nil => 'before responding', 'headers' => 'during the response headers',
      'chunked' => 'during a chunked response body',
      'Content-Length' => 'during a Content-Length response body' }.each do |framing, interruption|
      it "does not replay a POST if the server closes #{interruption}" do
        serve do
          post_request = with_socket do |socket|
            respond(socket)
            framing ? respond_incompletely(socket, framing) : read_request(socket)
          end
          next_request = with_socket { |socket| respond(socket) }
          [post_request, next_request]
        end

        expect(client.balance).to eq('status' => 'ok')
        expect { client.cancel_all_child_orders }.to raise_error(EOFError)
        expect(client.balance).to eq('status' => 'ok')
        expect(server_result).to eq(['POST /v1/me/cancelallchildorders HTTP/1.1',
                                     'GET /v1/me/getbalance HTTP/1.1'])
      end
    end
  end

  def ssl_context
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=#{hostname}")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    OpenSSL::SSL::SSLContext.new.tap do |ssl|
      ssl.cert = cert
      ssl.key = key
    end
  end

  def serve(&)
    server
    @server_thread = Thread.new(&)
  end

  def oversized_response_prefix(status, encoding)
    body = 'a' * (limit * 2)
    headers = "HTTP/1.1 #{status}\r\n"
    if encoding == :chunked
      return "#{headers}Transfer-Encoding: chunked\r\n\r\n#{(body.bytesize * 2).to_s(16)}\r\n#{body}"
    end

    buffer = StringIO.new
    prefix = Zlib::GzipWriter.wrap(buffer) do |gzip|
      gzip.write(body)
      gzip.flush(Zlib::SYNC_FLUSH)
      buffer.string.dup
    end
    "#{headers}Content-Encoding: gzip\r\nContent-Length: #{buffer.string.bytesize}\r\n\r\n#{prefix}"
  end

  def serve_encoded_response(encoding, payload, status = '200 OK')
    serve do
      with_socket do |socket|
        read_request(socket)
        socket.write("HTTP/1.1 #{status}\r\nContent-Encoding: #{encoding}\r\n#{payload}")
      end
    end
  end

  def write_deflate_chunks(socket, chunks)
    read_request(socket)
    socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: deflate\r\nTransfer-Encoding: chunked\r\n\r\n")
    chunks.each { |chunk| socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n") }
  end

  def respond_with_gzip(socket, compressed)
    read_request(socket)
    socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: #{compressed.bytesize}\r\n\r\n")
    socket.write(compressed)
  end

  def server_result
    Timeout.timeout(5) { @server_thread.value }
  end

  def padded_headers(status, size)
    padded = "#{status}X-Padding: ".ljust(size - 4, 'a')
    "#{padded}\r\n\r\n"
  end

  def read_after_connect_response(socket)
    socket.read(1)
  rescue Errno::ECONNRESET
    nil
  end

  def with_socket(acceptor = server)
    socket = acceptor.accept
    yield socket
  ensure
    socket&.close
  end

  def read_request(socket)
    request_line = socket.readline.strip
    content_length = 0
    while (header = socket.readline) != "\r\n"
      name, value = header.split(':', 2)
      content_length = value.to_i if name.casecmp?('Content-Length')
    end
    socket.read(content_length)
    request_line
  end

  def respond(socket)
    request_line = read_request(socket)
    body = '{"status":"ok"}'
    socket.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
    request_line
  end

  def respond_incompletely(socket, framing = 'chunked')
    request_line = read_request(socket)
    payload = case framing
              when 'headers'
                "Content-Length: 0\r\n"
              when 'chunked'
                "Transfer-Encoding: chunked\r\n\r\n4\r\npart\r\n"
              when 'trailers'
                "Transfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\nX-Trailer: value\r\n"
              else
                "Content-Length: 100\r\n\r\npart"
              end
    socket.write("HTTP/1.1 200 OK\r\n#{payload}")
    request_line
  end
end
