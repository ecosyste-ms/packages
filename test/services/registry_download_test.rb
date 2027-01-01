require 'test_helper'
require 'socket'

class RegistryDownloadTest < ActiveSupport::TestCase
  setup do
    @key = "registry-download-#{SecureRandom.hex(6)}"
    @cached = Rails.root.join('tmp', 'cache', 'ecosystems', @key)
    @importer = Ecosystem::Base.new(Registry.new)
    WebMock.disable!
  end

  teardown do
    WebMock.enable!
    FileUtils.rm_f(@cached)
  end

  test 'redirect bodies stay out of the file and streamed downloads can exceed the buffered limit' do
    stub_const(RemoteResponseLimit, :MAX_BYTES, 4) do
      serve("302 Found\r\nLocation: /index\r\n\r\nredirect", "200 OK\r\n\r\nindex data") do |url|
        assert_equal @cached, @importer.download_and_cache(url, @key)
        assert_equal 'index data', @cached.read
      end
    end
  end

  test 'a transient failure and a short read retry with an empty cache file' do
    serve("503 Unavailable\r\n\r\nerror", "200 OK\r\nContent-Length: 8\r\n\r\nshort", "200 OK\r\n\r\nindex") do |url|
      assert_equal @cached, @importer.download_and_cache(url, @key)
      assert_equal 'index', @cached.read
    end
  end

  test 'a rejected archive is not retried' do
    stub_const(BoundedArchive, :MAX_STREAM_BYTES, 8) do
      serve("200 OK\r\n\r\noversized", "200 OK\r\n\r\nindex") do |url|
        assert_nil @importer.download_and_cache(url, @key)
        refute @cached.exist?
      end
    end
  end

  test 'repeated short reads leave no partial cache entry' do
    serve(*Array.new(3, "200 OK\r\nContent-Length: 8\r\n\r\nshort")) do |url|
      assert_nil @importer.download_and_cache(url, @key)
      refute @cached.exist?
    end
  end

  test 'an attempt deadline interrupts a slow transfer and resets for the retry' do
    slow = proc do |socket|
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n")
      5.times do
        socket.write('a')
        sleep 0.08
      end
    rescue Errno::EPIPE, Errno::ECONNRESET
      nil
    end
    serve(slow, "200 OK\r\n\r\nindex") do |url|
      Tempfile.create do |file|
        RegistryDownload.fetch(url, file.path, deadline: 0.2)
        assert_equal 'index', File.read(file.path)
      end
    end
  end

  test 'RPM retries a truncated transfer without its partial bytes' do
    Dir.mktmpdir do |dir|
      importer = Ecosystem::Rpm.new(Registry.new(url: 'https://example.org', metadata: { 'distro' => 'fedora' }))
      importer.stubs(:cache_directory).returns(Pathname(dir))
      serve("200 OK\r\nContent-Length: 20\r\n\r\nincomplete", "200 OK\r\n\r\nindex") do |url|
        file = importer.primary_file(url, 'repodata/primary.xml.gz', Digest::SHA256.hexdigest('index'), Digest::SHA256)
        assert_equal 'index', file.read
      end
    end
  end

  def serve(*responses)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      responses.each do |response|
        server.accept.tap do |socket|
          socket.gets("\r\n\r\n")
          response.respond_to?(:call) ? response.call(socket) : socket.write("HTTP/1.1 #{response}")
        ensure
          socket.close
        end
      end
      server.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}/download"
  ensure
    thread&.kill&.join
    server&.close
  end
end
