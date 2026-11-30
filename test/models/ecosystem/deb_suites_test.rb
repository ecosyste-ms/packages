require "test_helper"

class DebSuitesTest < ActiveSupport::TestCase
  def sources_entry(version, build_depends: 'debhelper-compat (= 13)', directory: 'pool/main/o/openssl')
    <<~ENTRY
      Package: openssl
      Version: #{version}
      Directory: #{directory}
      Binary: openssl, libssl3
      Section: utils
      Homepage: https://www.openssl.org/
      Vcs-Browser: https://salsa.debian.org/debian/openssl
      Build-Depends: #{build_depends}
    ENTRY
  end

  def write_sources(dir, name, body, format)
    path = File.join(dir, name)
    case format
    when :gz then Zlib::GzipWriter.open(path) { |gz| gz.write(body) }
    when :xz
      File.write("#{path}.raw", body)
      system('xz', '--compress', '--stdout', "#{path}.raw", out: path, exception: true)
    end
    path
  end

  setup do
    @registry = Registry.create!(name: 'debian-12', version: '12', url: 'https://packages.debian.org/bookworm', ecosystem: 'debian', metadata: { 'codename' => 'bookworm' })
    @ecosystem = @registry.ecosystem_instance
  end

  test 'debian reads the release, updates and security suites' do
    assert_equal [
      { mirror: 'http://deb.debian.org/debian', suite: 'bookworm' },
      { mirror: 'http://deb.debian.org/debian', suite: 'bookworm-updates' },
      { mirror: 'http://security.debian.org/debian-security', suite: 'bookworm-security' }
    ], @ecosystem.suites
  end

  test 'archived debian releases use the archive security mirror and the old suite layout' do
    registry = Registry.new(name: 'debian-10', version: '10', ecosystem: 'debian', metadata: { 'codename' => 'buster', 'mirror' => 'http://archive.debian.org/debian' })

    assert_equal({ mirror: 'http://archive.debian.org/debian-security', suite: 'buster/updates' }, Ecosystem::Debian.new(registry).suites.last)
  end

  test 'ubuntu reads every suite from its own mirror' do
    registry = Registry.new(name: 'ubuntu-24.10', version: '24.10', ecosystem: 'ubuntu', metadata: { 'codename' => 'oracular', 'mirror' => 'http://old-releases.ubuntu.com/ubuntu' })

    assert_equal %w[oracular oracular-updates oracular-security], Ecosystem::Ubuntu.new(registry).suites.map { |suite| suite[:suite] }
    assert_equal ['http://old-releases.ubuntu.com/ubuntu'], Ecosystem::Ubuntu.new(registry).suites.map { |suite| suite[:mirror] }.uniq
  end

  test 'registry metadata can override the security mirror and suite' do
    registry = Registry.new(name: 'debian-12', ecosystem: 'debian', metadata: { 'codename' => 'bookworm', 'security_mirror' => 'http://mirror.example/debian-security', 'security_suite' => 'bookworm/updates' })

    assert_equal({ mirror: 'http://mirror.example/debian-security', suite: 'bookworm/updates' }, Ecosystem::Debian.new(registry).suites.last)
  end

  test 'parse_sources reads gzip and xz Sources files' do
    Dir.mktmpdir do |dir|
      gz = write_sources(dir, 'gz', sources_entry('3.0.20-1~deb12u2'), :gz)
      xz = write_sources(dir, 'xz', sources_entry('3.0.22-1~deb12u2'), :xz)

      assert_equal ['3.0.20-1~deb12u2'], @ecosystem.parse_sources(gz, 'main').map { |entry| entry[:version] }
      assert_equal ['3.0.22-1~deb12u2'], @ecosystem.parse_sources(xz, 'main').map { |entry| entry[:version] }
    end
  end

  test 'download_sources falls back to Sources.xz when a suite has no Sources.gz' do
    base = 'http://security.debian.org/debian-security/dists/bookworm-security/main/source/Sources'
    @ecosystem.expects(:download_and_cache).with("#{base}.gz", 'debian-bookworm-security-main').returns(nil)
    @ecosystem.expects(:download_and_cache).with("#{base}.xz", 'debian-bookworm-security-main').returns('/tmp/sources')

    assert_equal '/tmp/sources', @ecosystem.download_sources(@ecosystem.suites.last, 'main')
  end

  test 'packages_by_name keeps every version published across the suites and describes the package by the newest' do
    Dir.mktmpdir do |dir|
      files = {
        'bookworm' => write_sources(dir, 'main', sources_entry('3.0.20-1~deb12u2'), :gz),
        'bookworm-updates' => nil,
        'bookworm-security' => write_sources(dir, 'security', sources_entry('3.0.22-1~deb12u2', build_depends: 'debhelper-compat (= 13), perl:native',
                                                                            directory: 'pool/updates/main/o/openssl'), :xz)
      }
      @ecosystem.stubs(:components).returns(['main'])
      @ecosystem.stubs(:download_sources).with(has_entry(suite: 'bookworm'), 'main').returns(files['bookworm'])
      @ecosystem.stubs(:download_sources).with(has_entry(suite: 'bookworm-updates'), 'main').returns(nil)
      @ecosystem.stubs(:download_sources).with(has_entry(suite: 'bookworm-security'), 'main').returns(files['bookworm-security'])

      entry = @ecosystem.packages_by_name['openssl']

      assert_equal '3.0.22-1~deb12u2', entry[:version]
      assert_equal 'bookworm-security', entry[:suite]
      assert_equal [['3.0.20-1~deb12u2', 'bookworm'], ['3.0.22-1~deb12u2', 'bookworm-security']], entry[:versions].map { |v| [v[:number], v[:suite]] }

      versions = @ecosystem.versions_metadata({ name: 'openssl' }, [])
      assert_equal [['3.0.20-1~deb12u2', 'bookworm'], ['3.0.22-1~deb12u2', 'bookworm-security']], versions.map { |v| [v[:number], v[:metadata][:suite]] }
      assert_equal versions, @ecosystem.versions_metadata({ name: 'openssl' }, ['3.0.20-1~deb12u2'])
      assert_equal %w[pool/main/o/openssl pool/updates/main/o/openssl], versions.map { |v| v[:metadata][:directory] }
      assert_equal ['openssl, libssl3', 'openssl, libssl3'], versions.map { |v| v[:metadata][:binary] }

      pkg_metadata = @ecosystem.map_package_metadata(entry)
      assert_equal %w[debhelper-compat], @ecosystem.dependencies_metadata('openssl', '3.0.20-1~deb12u2', pkg_metadata).map { |d| d[:package_name] }
      assert_equal %w[debhelper-compat perl:native], @ecosystem.dependencies_metadata('openssl', '3.0.22-1~deb12u2', pkg_metadata).map { |d| d[:package_name] }
    end
  end

  test 'download_url uses the security mirror and the pool directory of the suite the version came from' do
    package = Package.new(ecosystem: 'debian', name: 'openssl', metadata: { 'component' => 'main' })
    security = package.versions.build(number: '3.0.22-1~deb12u2', metadata: { 'suite' => 'bookworm-security', 'directory' => 'pool/updates/main/o/openssl' })
    release = package.versions.build(number: '3.0.20-1~deb12u2', metadata: { 'suite' => 'bookworm', 'directory' => 'pool/main/o/openssl' })

    assert_equal 'http://security.debian.org/debian-security/pool/updates/main/o/openssl/openssl_3.0.22-1~deb12u2.orig.tar.gz', @ecosystem.download_url(package, security)
    assert_equal 'http://deb.debian.org/debian/pool/main/o/openssl/openssl_3.0.20-1~deb12u2.orig.tar.gz', @ecosystem.download_url(package, release)
  end

  test 'download_url keeps the ubuntu pool layout for security versions' do
    registry = Registry.new(name: 'ubuntu-24.04', ecosystem: 'ubuntu', metadata: { 'codename' => 'noble' })
    package = Package.new(ecosystem: 'ubuntu', name: 'openssl', metadata: { 'component' => 'main' })
    version = package.versions.build(number: '3.0.13-0ubuntu3.16', metadata: { 'suite' => 'noble-security', 'directory' => 'pool/main/o/openssl' })

    assert_equal 'http://archive.ubuntu.com/ubuntu/pool/main/o/openssl/openssl_3.0.13-0ubuntu3.16.orig.tar.gz', Ecosystem::Ubuntu.new(registry).download_url(package, version)
  end

  test 'legacy security and updates suites do not share a cache file' do
    registry = Registry.new(name: 'debian-10', version: '10', ecosystem: 'debian', metadata: { 'codename' => 'buster', 'mirror' => 'http://archive.debian.org/debian' })
    ecosystem = Ecosystem::Debian.new(registry)
    updates, security = ecosystem.suites.last(2)
    cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
    keys = ['debian-buster-updates-main', 'debian-buster%2Fupdates-main']
    keys.each { |key| FileUtils.rm_f(cache_dir.join(key)) }
    ecosystem.stubs(:system).with('wget', '-q', '-P', anything, anything) do |_wget, _q, _p, dir, url|
      next false unless url.end_with?('.gz')
      Zlib::GzipWriter.open(File.join(dir, 'Sources.gz')) { |gz| gz.write(sources_entry(url.include?('debian-security') ? '1.1.1n-0+deb10u6' : '1.1.1n-0+deb10u3')) }
      true
    end.returns(true)

    assert_equal ['1.1.1n-0+deb10u3'], ecosystem.fetch_packages_for_component('main', suite: updates).map { |entry| entry[:version] }
    assert_equal ['1.1.1n-0+deb10u6'], ecosystem.fetch_packages_for_component('main', suite: security).map { |entry| entry[:version] }
    assert_equal ['buster/updates'], ecosystem.fetch_packages_for_component('main', suite: security).map { |entry| entry[:suite] }
  ensure
    keys&.each { |key| FileUtils.rm_f(cache_dir.join(key)) }
  end

  test 'parse_sources raises when xz fails part way through and the suite is skipped' do
    Dir.mktmpdir do |dir|
      xz = write_sources(dir, 'xz', sources_entry('3.0.22-1~deb12u2') * 200, :xz)
      File.truncate(xz, File.size(xz) - 40)

      assert_raises(Ecosystem::Deb::IncompleteSources) { @ecosystem.parse_sources(xz, 'main') }

      @ecosystem.stubs(:download_sources).returns(xz)
      assert_equal [], @ecosystem.fetch_packages_for_component('main', suite: @ecosystem.suites.last)
    end
  end

  test 'the hourly batch repairs existing versions, dependencies and maintainers from Sources' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian', last_synced_at: 2.months.ago)
    old = package.versions.create!(number: '1:3.0.22-1', metadata: { 'custom' => true })
    target = @registry.packages.create!(name: 'googletest', ecosystem: 'debian')
    old.dependencies.create!(package: target, package_name: 'googletest', ecosystem: 'debian', kind: 'build', requirements: '*')
    cmake = old.dependencies.create!(package_name: 'cmake', ecosystem: 'debian', kind: 'build', requirements: '>= 3')
    historical = package.versions.create!(number: '1:3.0.21-1')
    digest = 'a' * 64
    deps = "cmake (>= 3), googletest [amd64] <!nocheck> |\n libgtest-dev <!nocheck>"
    make_entry = lambda do |revision|
      sources_entry("1:3.0.22-#{revision}", build_depends: deps) + <<~FILES
        Maintainer: Debian OpenSSL Team <pkg-openssl-devel@lists.debian.org>
        Checksums-Sha256:
         #{'b' * 64} 120 openssl_3.0.22-#{revision}.debian.tar.xz
         #{digest} 12345 openssl_3.0.22.orig.tar.gz
      FILES
    end
    Dir.mktmpdir do |dir|
      release = write_sources(dir, 'main', make_entry.call(1), :gz)
      security = write_sources(dir, 'security', make_entry.call(2), :xz)
      empty = write_sources(dir, 'updates', '', :gz)
      debian = Ecosystem::Debian.any_instance
      debian.stubs(:components).returns(['main'])
      debian.expects(:download_sources).with(has_entry(suite: 'bookworm'), 'main').returns(release).once
      debian.expects(:download_sources).with(has_entry(suite: 'bookworm-updates'), 'main').returns(empty).once
      debian.expects(:download_sources).with(has_entry(suite: 'bookworm-security'), 'main').returns(security).once
      Registry.sync_in_batches_outdated

      assert_operator package.reload.last_synced_at, :>, 1.minute.ago
      assert_equal ['pkg-openssl-devel@lists.debian.org'], package.maintainers.pluck(:email)
      assert_equal true, old.reload.metadata['custom']
      assert_equal cmake.id, old.dependencies.find_by!(package_name: 'cmake').id
      assert_equal target.id, old.dependencies.find_by!(package_name: 'googletest').package_id
      assert_equal 0, historical.dependencies.count
      numbers = package.versions.where(integrity: "sha256-#{digest}").order(:number).pluck(:number)
      assert_equal %w[1:3.0.22-1 1:3.0.22-2], numbers
      assert_equal 'http://deb.debian.org/debian/pool/main/o/openssl/openssl_3.0.22.orig.tar.gz', old.download_url
      assert_equal deps.squish, old.metadata.dig('build_dependencies', 'build_depends')
      assert_equal [['cmake', '>= 3', false], ['googletest', '*', true], ['libgtest-dev', '*', true]],
                   old.dependencies.order(:package_name).pluck(:package_name, :requirements, :optional)
    end
  end

  test 'a status check requires all published components before recording removal' do
    package = @registry.packages.create!(name: 'gone', ecosystem: 'debian', last_synced_at: 2.months.ago)
    checked_at = package.reload.last_synced_at
    suite = @ecosystem.suites.last
    debian = Ecosystem::Debian.any_instance
    debian.stubs(:suites).returns([suite])
    debian.stubs(:components).returns(%w[main non-free-firmware])
    Dir.mktmpdir do |dir|
      index = write_sources(dir, 'empty', '', :gz)
      debian.stubs(:download_sources).with(suite, 'main').returns(index)
      debian.stubs(:download_sources).with(suite, 'non-free-firmware').returns(nil)
      url = "#{suite[:mirror]}/dists/#{suite[:suite]}/Release"
      stub_request(:get, url).to_return(body: "Components: updates/main updates/non-free-firmware\n")
      assert_raises(Ecosystem::Deb::IncompleteSources) { package.check_status }
      assert_equal 'active', package.reload[:status]
      assert_equal checked_at, package.last_synced_at

      stub_request(:get, url).to_return(body: "Components: updates/main\n")
      package.check_status
      assert_equal 'removed', package.reload[:status]
    end
  end

  test 'corrupt compressed input cannot remove a package' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    Tempfile.create do |file|
      file.write('invalid archive')
      file.flush
      @ecosystem.stubs(:download_sources).returns(file.path)
      assert_raises(Ecosystem::Deb::IncompleteSources) { package.check_status }
      assert_equal 'active', package.reload[:status]
    end
  end

  test 'version refresh keeps native source archives and revisions sharing a tarball distinct' do
    package = @registry.packages.create!(name: 'apt', ecosystem: 'debian')
    source = lambda do |number, filename|
      <<~ENTRY
        Package: apt
        Version: #{number}
        Directory: pool/main/a/apt
        Files:
         #{'0' * 32} 123 #{filename}
        Checksums-Sha256:
         #{'a' * 64} 123 #{filename}
      ENTRY
    end
    Dir.mktmpdir do |dir|
      entries = [source.call('2.6.1', 'apt_2.6.1.tar.xz'), source.call('2.6.2-1', 'apt_2.6.2.orig.tar.xz'),
                 source.call('2.6.2-2', 'apt_2.6.2.orig.tar.xz')]
      file = write_sources(dir, 'sources', entries.join("\n"), :gz)
      Ecosystem::Debian.any_instance.stubs(:download_sources).returns(file)
      2.times { package.update_versions }
      assert_equal %w[2.6.1 2.6.2-1 2.6.2-2], package.versions.order(:number).pluck(:number)
      version = package.versions.find_by!(number: '2.6.1')
      assert_equal 'http://deb.debian.org/debian/pool/main/a/apt/apt_2.6.1.tar.xz', version.download_url
      assert_equal "sha256-#{'a' * 64}", version.integrity
    end
  end

  test 'syncing a package records the versions from every suite' do
    entry = { name: 'openssl', version: '3.0.22-1~deb12u2', suite: 'bookworm-security', homepage: 'https://www.openssl.org/',
              repository_url: 'https://salsa.debian.org/debian/openssl', section: 'utils', metadata: { component: 'main' },
              versions: [{ number: '3.0.20-1~deb12u2', suite: 'bookworm', metadata: { component: 'main' } },
                         { number: '3.0.22-1~deb12u2', suite: 'bookworm-security', metadata: { component: 'main' } }] }
    @ecosystem.instance_variable_set(:@packages_by_name, { 'openssl' => entry })
    @registry.stubs(:ecosystem_instance).returns(@ecosystem)
    Package.any_instance.stubs(:update_repo_metadata_async)

    @registry.sync_package('openssl')

    package = @registry.packages.find_by!(name: 'openssl')
    assert_equal({ '3.0.20-1~deb12u2' => 'bookworm', '3.0.22-1~deb12u2' => 'bookworm-security' }, package.versions.to_h { |v| [v.number, v.metadata['suite']] })
    assert_equal '3.0.22-1~deb12u2', package.latest_release_number
  end
end
