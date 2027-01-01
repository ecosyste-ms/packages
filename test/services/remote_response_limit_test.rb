require 'test_helper'
require 'socket'
require 'zlib'

class RemoteResponseLimitTest < ActiveSupport::TestCase
  setup do
    WebMock.disable!
  end

  teardown do
    WebMock.enable!
  end

  test 'limits inflated data before handing chunks to the caller' do
    received = 0
    stub_const(RemoteResponseLimit, :MAX_BYTES, 1024) do
      serve(Zlib.gzip('x' * 65536), 'Content-Encoding: gzip') do |uri|
        assert_raises(RemoteResponseLimit::Exceeded) do
          Net::HTTP.get_response(uri) { |response| response.read_body { |part| received += part.bytesize } }
        end
      end
    end
    assert_operator received, :<=, 1024
  end

  test 'the default Faraday adapter rejects oversized decoded and chunked bodies' do
    stub_const(RemoteResponseLimit, :MAX_BYTES, 1024) do
      serve(Zlib.gzip('x' * 65536), 'Content-Encoding: gzip') do |uri|
        assert_raises(Faraday::ConnectionFailed) { Faraday.get(uri) }
      end
      serve("300\r\n#{'a' * 768}\r\n300\r\n#{'b' * 768}\r\n0\r\n\r\n", 'Transfer-Encoding: chunked') do |uri|
        assert_raises(Faraday::ConnectionFailed) { Faraday.get(uri) }
      end
      serve(Zlib.gzip('x' * 1024), 'Content-Encoding: gzip') do |uri|
        assert_equal 'x' * 1024, Faraday.get(uri).body
      end
    end
  end

  def serve(body, header)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      socket = server.accept
      socket.gets("\r\n\r\n")
      socket.write("HTTP/1.1 200 OK\r\n#{header}\r\nConnection: close\r\n\r\n", body)
    ensure
      socket&.close
    end
    yield URI("http://127.0.0.1:#{server.addr[1]}/")
  ensure
    thread&.kill&.join
    server&.close
  end
end
