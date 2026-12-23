require 'test_helper'

class RegistryImportCoverageTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: 'debian-13', ecosystem: 'debian', version: '13',
                                 url: 'https://packages.debian.org/trixie', metadata: { codename: 'trixie' })
    @source = @registry.ecosystem_instance
  end

  def coverage
    Registry.find(@registry.id).metadata.fetch('import_coverage')
  end

  test 'a registry loaded before a scan preserves coverage when extra counts change' do
    stale = Registry.find(@registry.id)
    @source.stubs(:all_package_names).returns(['redis'])
    @registry.missing_package_names
    snapshot = coverage
    assert stale.update_extra_counts
    assert_equal snapshot, coverage
    assert_equal 0, stale.reload.metadata.fetch('funded_packages_count')
  end

  test 'language registries retain their existing metadata' do
    registry = Registry.create!(name: 'rubygems.org', ecosystem: 'rubygems', url: 'https://rubygems.org')
    registry.stubs(:all_package_names).returns(['rails'])
    assert_equal ['rails'], registry.missing_package_names
    refute registry.reload.metadata.key?('import_coverage')
  end

  test 'Nixpkgs coverage retains Last-Modified across memory and disk cache hits' do
    registry = Registry.create!(name: 'nixpkgs-26.05', ecosystem: 'nixpkgs', version: '26.05',
                                url: 'https://channels.nixos.org/nixos-26.05')
    source = registry.ecosystem_instance
    Ecosystem::Nixpkgs.clear_packages_cache!
    Dir.mktmpdir do |dir|
      Rails.stubs(:root).returns(Pathname.new(dir))
      stub_request(:get, source.packages_url).to_return(
        body: Brotli.deflate({ packages: { redis: { pname: 'redis' } } }.to_json),
        headers: { 'Last-Modified' => 'Thu, 12 Nov 2026 11:15:00 GMT' }
      )
      3.times do |i|
        Ecosystem::Nixpkgs.clear_packages_cache! if i == 2
        assert_equal ['redis'], Registry.find(registry.id).missing_package_names
        assert_equal '2026-11-12', registry.reload.metadata.dig('import_coverage', 'index_date')
      end
      assert_requested :get, source.packages_url, times: 1
    end
  ensure
    Ecosystem::Nixpkgs.clear_packages_cache!
  end

  test 'skipped FreeBSD records preserve the previous complete comparison' do
    registry = Registry.create!(name: 'freebsd-14', ecosystem: 'freebsd', url: 'https://pkg.freebsd.org/')
    Tempfile.create('packagesite') do |file|
      [nil, [], { 'name' => '' }].each do |invalid|
        row = Registry.find(registry.id)
        row.ecosystem_instance.stubs(:packagesite_yaml_path).returns(file.path)
        records = [{ 'name' => 'redis' }, invalid].compact
        File.write(file.path, records.map(&:to_json).join("\n"))
        assert_equal ['redis'], row.missing_package_names
        snapshot = row.reload.metadata.fetch('import_coverage')
        if invalid
          assert_equal 'partial', snapshot['state']
          assert_equal 'complete', snapshot.dig('last_complete', 'state')
        else
          assert_equal 'complete', snapshot['state']
        end
      end
    end
  end

  test 'failed download and extraction commands discard partial index files' do
    registry = Registry.create!(name: 'alpine-edge', ecosystem: 'alpine', version: 'edge',
                                url: 'https://dl-cdn.alpinelinux.org/alpine/edge')
    source = registry.ecosystem_instance
    source.define_singleton_method(:system) do |command, *args|
      if command == 'wget'
        File.write(File.join(args[-2], 'APKINDEX.tar.gz'), 'truncated')
        args.last.include?('/community/')
      else
        File.write(File.join(args.last, 'APKINDEX'), "P:busybox\nV:1.37.0-r18\n")
        false
      end
    end
    Dir.mktmpdir do |dir|
      Rails.stubs(:root).returns(Pathname.new(dir))
      assert_empty registry.missing_package_names
      assert_equal 'failed', registry.reload.metadata.dig('import_coverage', 'state')
      assert_empty Dir.glob("#{dir}/tmp/cache/ecosystems/*")
    end
  end

  test 'daily sync counts distinct names before scheduling missing and removed packages' do
    @registry.packages.create!(name: 'redis', ecosystem: 'debian', status: 'removed')
    @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    @registry.packages.create!(name: 'old', ecosystem: 'debian')
    @source.stubs(:all_package_names).returns(%w[openssl redis redis evince])
    @registry.expects(:sync_packages).with(%w[redis evince])
    @registry.sync_missing_packages_async

    assert_equal 'trixie', @registry.reload.metadata['codename']
    assert_equal 'complete', coverage['state']
    assert_equal 3, coverage['published']
    assert_equal 2, coverage['matched']
    assert_equal 1, coverage['inactive']
    refute coverage.key?('interrupted')
    assert_equal 1, coverage['missing']
    assert_equal 1, coverage['unlisted']
    assert_in_delta Time.current, Time.iso8601(coverage['checked_at']), 2
  end

  test 'a missing Alpine component leaves the scan partial and available packages can still sync' do
    registry = Registry.create!(name: 'alpine-v3.22', ecosystem: 'alpine', version: 'v3.22',
                                url: 'https://dl-cdn.alpinelinux.org/alpine/v3.22')
    Tempfile.create('APKINDEX') do |file|
      file.write("P:busybox\nV:1.37.0-r18\n")
      file.flush
      registry.ecosystem_instance.stubs(:download_and_cache).returns(file.path, nil)
      assert_equal ['busybox'], registry.missing_package_names
    end
    snapshot = registry.reload.metadata.fetch('import_coverage')
    assert_equal 'partial', snapshot['state']
    refute snapshot.key?('unlisted')
  end

  test 'a failed Gentoo refresh cannot replace a complete comparison with cached names' do
    registry = Registry.create!(name: 'gentoo-portage', ecosystem: 'gentoo', url: 'https://packages.gentoo.org/')
    root = Rails.root.join('test/fixtures/files/gentoo/md5-cache')
    registry.ecosystem_instance.stubs(:md5_cache_root).returns(root)
    registry.ecosystem_instance.stubs(:refresh_md5_cache).returns(root, nil)
    assert_includes registry.missing_package_names, 'app-misc/demo'
    complete = registry.reload.metadata.fetch('import_coverage')
    assert_equal 'complete', complete['state']
    assert_includes registry.missing_package_names, 'app-misc/demo'
    snapshot = registry.reload.metadata.fetch('import_coverage')
    assert_equal 'partial', snapshot['state']
    assert_equal complete, snapshot['last_complete']
  end

  test 'a capped scan keeps the last complete comparison through failed and empty fetches' do
    names = (1..10_001).map { |n| "pkg-#{n}" }
    @source.stubs(:all_package_names).returns(names.first(6_000), names).raises(Timeout::Error).returns([])
    assert_equal names.first(5_000), @registry.missing_package_names
    complete = coverage
    assert_equal 'complete', complete['state']
    assert_equal 6_000, complete['missing']

    assert_equal names.first(5_000), @registry.missing_package_names
    assert_equal 'partial', coverage['state']
    assert_equal 10_001, coverage['published']
    assert_equal 10_000, coverage['scanned']
    assert_equal 10_000, coverage['missing']
    refute coverage.key?('unlisted')
    assert_equal complete, coverage['last_complete']

    2.times do
      assert_empty @registry.missing_package_names
      assert_equal 'failed', coverage['state']
      assert_equal complete, coverage['last_complete']
    end
  end
end
