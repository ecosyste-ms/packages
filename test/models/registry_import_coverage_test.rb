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

  test 'one malformed version does not block other updates or new packages' do
    @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    @registry.packages.create!(name: 'curl', ecosystem: 'debian')
    @source.stubs(:all_package_names).returns(%w[openssl curl redis])
    @source.stubs(:catalog_version_numbers).with('openssl').raises(ArgumentError, 'invalid entry')
    @source.stubs(:catalog_version_numbers).with('curl').returns(['2.0'])
    @registry.expects(:sync_package).with('redis', force: false)
    @registry.expects(:sync_package).with('curl', force: true)
    @registry.sync_missing_packages_async
    assert_equal ['complete', 1], coverage.values_at('state', 'missing')
  end

  test 'daily sync still checks existing packages beyond the new name limit' do
    names = Array.new(10_000) { |i| "new-#{i}" }
    @registry.packages.create!(name: 'curl', ecosystem: 'debian')
    @source.stubs(:all_package_names).returns(names + ['curl'])
    @source.stubs(:catalog_version_numbers).with('curl').returns(['2.0'])
    @registry.expects(:sync_packages).with(names.first(Registry::MISSING_PACKAGE_NAMES_LIMIT))
    @registry.expects(:sync_packages).with(['curl'], force: true)
    @registry.sync_missing_packages_async
    assert_equal ['complete', 10_001, 10_000], coverage.values_at('state', 'scanned', 'missing')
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

  test 'official Arch scans both pages and preserves the registry kind' do
    registry = Registry.create!(name: 'archlinux.org', ecosystem: 'arch', url: 'https://archlinux.org',
                                metadata: { kind: 'official' })
    registry.packages.create!(name: 'jq', ecosystem: 'arch')
    [1, 2].each do |page|
      stub_request(:get, "https://archlinux.org/packages/search/json/?page=#{page}")
        .to_return(body: file_fixture("arch/official_page#{page}.json"))
    end

    registry.expects(:sync_packages).with(%w[iptables zlib])
    registry.sync_missing_packages_async
    assert_equal 'official', registry.reload.metadata['kind']
    scan = registry.metadata.fetch('import_coverage')
    assert_equal ['complete', 3, 1, 2], scan.values_at('state', 'published', 'matched', 'missing')
  end

  test 'AUR still imports missing names without recording official distribution coverage' do
    registry = Registry.create!(name: 'aur.archlinux.org', ecosystem: 'arch', url: 'https://aur.archlinux.org',
                                metadata: { kind: 'aur' })
    registry.stubs(:all_package_names).returns(['yay'])
    assert_equal ['yay'], registry.missing_package_names
    refute registry.reload.metadata.key?('import_coverage')
  end

  test 'F-Droid scans application IDs before importing missing apps in batches' do
    registry = Registry.create!(name: 'f-droid.org', ecosystem: 'fdroid', url: 'https://f-droid.org')
    registry.packages.create!(name: 'org.andstatus.game2048', ecosystem: 'fdroid')
    stub_request(:get, 'https://f-droid.org/repo/index-v1.json').to_return(body: file_fixture('fdroid/index-v1.json'))
    registry.expects(:sync_packages).with(%w[eu.quelltext.counting org.secuso.privacyfriendly2048])
    registry.expects(:sync_packages).with(['org.andstatus.game2048'], force: true)
    registry.sync_missing_packages_async
    scan = registry.reload.metadata.fetch('import_coverage')
    assert_equal ['complete', 3, 1, 2], scan.values_at('state', 'published', 'matched', 'missing')
  end

  test 'Spack records the whole scan even when the missing package queue is capped' do
    registry = Registry.create!(name: 'spack.io', ecosystem: 'spack', url: 'https://packages.spack.io')
    stub_request(:get, 'https://packages.spack.io/data/repology.json').to_return(body: file_fixture('spack/repology.json'))
    registry.expects(:sync_packages_async).with { |names, **| names.size == Registry::MISSING_PACKAGE_NAMES_LIMIT }
    registry.sync_missing_packages_async
    scan = registry.reload.metadata.fetch('import_coverage')
    assert_equal ['complete', 6438, 6438], scan.values_at('state', 'scanned', 'missing')
  end

  test 'vcpkg counts the default baseline and leaves listed inactive ports out of the missing queue' do
    registry = Registry.create!(name: 'vcpkg.io', ecosystem: 'vcpkg', url: 'https://vcpkg.io')
    registry.packages.create!(name: '7zip', ecosystem: 'vcpkg', status: 'removed')
    stub_request(:get, 'https://raw.githubusercontent.com/microsoft/vcpkg/master/versions/baseline.json')
      .to_return(body: file_fixture('vcpkg/baseline.json'))
    registry.expects(:sync_packages_async).with { |names, **| names.size == 4 && !names.include?('7zip') }
    registry.sync_missing_packages_async
    scan = registry.reload.metadata.fetch('import_coverage')
    assert_equal ['complete', 5, 1, 4], scan.values_at('state', 'published', 'inactive', 'missing')
  end

  test 'Flathub keeps its last complete AppStream scan when the index fails' do
    registry = Registry.create!(name: 'flathub.org', ecosystem: 'flathub', url: 'https://flathub.org')
    registry.packages.create!(name: 'org.gimp.GIMP', ecosystem: 'flathub')
    url = 'https://flathub.org/api/v2/appstream'
    stub_request(:get, url).to_return(body: file_fixture('flathub/appstream'))
    registry.expects(:sync_packages_async).with { |names, **| names.size == 4 }
    registry.sync_missing_packages_async
    scan = registry.reload.metadata.fetch('import_coverage')
    assert_equal ['complete', 5, 1, 4], scan.values_at('state', 'published', 'matched', 'missing')

    stub_request(:get, url).to_return(status: 503)
    assert_empty registry.missing_package_names
    failed = registry.reload.metadata.fetch('import_coverage')
    assert_equal 'failed', failed['state']
    assert_equal scan, failed['last_complete']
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
    stub_request(:get, %r{alpinelinux.org/alpine/edge/.*/APKINDEX.tar.gz}).to_return(status: 503)
    stub_request(:get, "#{registry.url}/community/x86_64/APKINDEX.tar.gz").to_return(body: 'truncated')
    source.define_singleton_method(:system) do |*args, out:, **options|
      File.write(out, "P:busybox\nV:1.37.0-r18\n")
      false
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
    @source.stubs(:packages).returns(%w[openssl redis redis evince].map { |name| { name: name, version: '1.0' } })
    @registry.expects(:sync_packages).with(['openssl'], force: true)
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

  test 'daily sync imports a changed FreeBSD port once even inside the cooldown' do
    registry = Registry.create!(name: 'freebsd-14-amd64', ecosystem: 'freebsd',
                                url: 'https://pkg.freebsd.org/FreeBSD:14:amd64/latest')
    registry.ecosystem_instance.stubs(:packagesite_yaml_path).returns(file_fixture('freebsd/packagesite.yaml').to_s)
    package = registry.packages.create!(name: 'aa-styled', ecosystem: 'freebsd', last_synced_at: 1.hour.ago)
    package.versions.create!(registry: registry, number: '0.0.9')

    registry.sync_missing_packages_async
    assert_equal %w[0.0.9 0.1.0], package.versions.order(:number).pluck(:number)
    assert_equal 1, registry.reload.metadata.dig('import_coverage', 'missing')

    current = package.versions.find_by!(number: '0.1.0')
    current.update!(status: 'removed')
    registry.sync_missing_packages_async
    assert_nil current.reload.status
    registry.expects(:sync_package).never
    registry.sync_missing_packages_async
    assert_equal 0, registry.reload.metadata.dig('import_coverage', 'missing')
  end

  test 'daily sync restores only the published APK revision when an Alpine package returns' do
    registry = Registry.create!(name: 'alpine-edge', ecosystem: 'alpine', version: 'edge', url: 'https://example.org/alpine')
    registry.ecosystem_instance.stubs(:packages).returns([
      { 'P' => 'busybox', 'V' => '1.37.0-r18', 'A' => 'x86_64', 'r' => 'main', 't' => '1750000000' }
    ])
    package = registry.packages.create!(name: 'busybox', ecosystem: 'alpine', last_synced_at: Time.current)
    historical = package.versions.create!(registry: registry, number: '1.37.0-r17')
    current = package.versions.create!(registry: registry, number: '1.37.0-r18')
    package.update!(status: 'removed')
    package.check_status
    assert_equal 'active', package.reload[:status]
    assert_equal 'removed', current.reload.status

    registry.sync_missing_packages_async
    assert_nil current.reload.status
    assert_equal 'removed', historical.reload.status
    assert_equal current.number, package.reload.latest_release_number
    registry.expects(:sync_package).never
    registry.sync_missing_packages_async
  end

  %w[alpine adelie postmarketos].each do |ecosystem|
    test "daily #{ecosystem} sync imports APK revisions and skips inactive packages" do
      registry = Registry.create!(name: ecosystem, ecosystem: ecosystem, url: "https://example.org/#{ecosystem}")
      registry.ecosystem_instance.stubs(:packages).returns(%w[busybox retired].map do |name|
        { 'P' => name, 'V' => '1.37.0-r18', 'A' => 'x86_64', 'r' => 'main', 't' => '1750000000' }
      end)
      package = registry.packages.create!(name: 'busybox', ecosystem: ecosystem, last_synced_at: 1.hour.ago)
      package.versions.create!(registry: registry, number: '1.37.0-r17')
      retired = registry.packages.create!(name: 'retired', ecosystem: ecosystem, status: 'removed')

      registry.sync_missing_packages_async
      assert_equal %w[1.37.0-r17 1.37.0-r18], package.versions.order(:number).pluck(:number)
      assert_empty retired.versions
      assert_equal 0, registry.reload.metadata.dig('import_coverage', 'missing')
    end
  end

  test 'daily Debian sync finds a missing suite version even when the newest is stored' do
    @source.stubs(:packages).returns([{ name: 'openssl', version: '3.0.1', suite: 'stable' },
                                      { name: 'openssl', version: '3.0.2', suite: 'security' }])
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    package.versions.create!(registry: @registry, number: '3.0.2')
    @registry.expects(:sync_package).with('openssl', force: true).once
    @registry.sync_missing_packages_async
    assert_equal 0, coverage['missing']
  end

  test 'the refresh limit leaves room for new names and later scans drain the backlog' do
    registry = Registry.create!(name: 'guix', ecosystem: 'guix', url: 'https://guix.gnu.org')
    registry.ecosystem_instance.stubs(:packages).returns(%w[hello bash grep].to_h do |name|
      [name, [{ 'name' => name, 'version' => '1.0' }, { 'name' => name, 'version' => '2.0' }]]
    end)
    %w[hello bash].each do |name|
      package = registry.packages.create!(name: name, ecosystem: 'guix')
      package.versions.create!(registry: registry, number: '2.0')
    end

    Rails.logger.expects(:warn).with(regexp_matches(/guix .*2 packages need updates, deferring 1/))
    stub_const(Registry, :CATALOG_REFRESH_LIMIT, 1) do
      registry.sync_missing_packages_async
      assert_equal 2, registry.packages.find_by!(name: 'grep').versions.count
      assert_equal 5, registry.versions.count
      registry.sync_missing_packages_async
      assert_equal 6, registry.versions.count
    end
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
