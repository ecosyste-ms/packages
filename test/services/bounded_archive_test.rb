require 'test_helper'

class BoundedArchiveTest < ActiveSupport::TestCase
  test 'AUR rejects a compressed record with no newline before parsing it' do
    registry = Registry.new(url: 'https://aur.archlinux.org', ecosystem: 'arch', metadata: { 'kind' => 'aur' })
    stub_request(:get, 'https://aur.archlinux.org/packages-meta-ext-v1.json.gz')
      .to_return(body: Zlib.gzip('x' * 65536))
    stub_const(BoundedArchive, :MAX_LINE_BYTES, 1024) do
      assert_raises(RemoteResponseLimit::Exceeded) { Ecosystem::Arch.new(registry).prepare_batch_sync }
    end
  end

  test 'Nix rejects oversized Brotli data before writing the cache' do
    registry = Registry.new(url: 'https://channels.nixos.org/nixos-unstable', version: 'unstable', ecosystem: 'nixpkgs')
    importer = Ecosystem::Nixpkgs.new(registry)
    stub_request(:get, importer.packages_url).to_return(body: Brotli.deflate('x' * 131072))
    stub_const(Ecosystem::Nixpkgs, :MAX_INDEX_BYTES, 65536) do
      assert_raises(RemoteResponseLimit::Exceeded) { importer.download_and_cache_packages(ttl: 0.seconds) }
    end
  end

  test 'short lines count toward the total stream limit' do
    lines = []
    assert_raises(RemoteResponseLimit::Exceeded) do
      BoundedArchive.each_line(StringIO.new("a\nb\nc\n"), limit: 4) { |line| lines << line }
    end
    assert_equal ["a\n", "b\n"], lines
  end

  test 'the gzip limit includes earlier chunks and permits exact fits' do
    stub_const(BoundedArchive, :MAX_BUFFERED_BYTES, 65536) do
      assert_equal 'a' * 65536, BoundedArchive.gunzip(Zlib.gzip('a' * 65536))
      assert_raises(RemoteResponseLimit::Exceeded) { BoundedArchive.gunzip(Zlib.gzip('a' * 65537)) }
    end
  end

  test 'tar entries skipped during lookup count toward the archive limit' do
    body = file_fixture('cran/AssetAllocation_0.1.0.tar.gz').read
    stub_const(BoundedArchive, :MAX_STREAM_BYTES, 1024) do
      assert_raises(RemoteResponseLimit::Exceeded) { Ecosystem::Base.new(Registry.new).tarball_entry(body, 'missing') }
    end
  end

  test 'Conda stops parsing when the stream exceeds the budget' do
    io = StringIO.new({ packages: {}, padding: 'x' * 65536 }.to_json)
    stub_const(BoundedArchive, :MAX_STREAM_BYTES, 1024) do
      assert_raises(RemoteResponseLimit::Exceeded) { Ecosystem::Conda::Repodata.new.parse(BoundedArchive.new(io)) }
    end
    assert_operator io.pos, :<=, 1025
  end
end
