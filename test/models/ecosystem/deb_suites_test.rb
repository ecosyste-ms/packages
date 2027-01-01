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

  test 'daily sync restores a relisted version of an active source package' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian', last_synced_at: Time.current)
    version = package.versions.create!(number: '3.0.20-1', status: 'removed')
    Dir.mktmpdir do |dir|
      release = write_sources(dir, 'release', sources_entry(version.number), :gz)
      @ecosystem.stubs(:components).returns(['main'])
      @ecosystem.stubs(:download_sources).returns(release)
      @registry.sync_missing_packages_async
      assert_nil version.reload.status
      @registry.expects(:sync_package).never
      @registry.sync_missing_packages_async
    end
  end

  test 'Docker usage matches the distro even when packages share a component and name' do
    load Rails.root.join('db/deb_seeds.rb')
    parrot, devuan = %w[parrot-7 devuan-6].map do |name|
      Registry.find_by!(name: name).packages.create!(name: 'bash', ecosystem: 'deb', namespace: 'main')
    end
    url = 'https://docker.ecosyste.ms/api/v1/usage/'
    assert_equal "#{url}deb/parrot%2Fbash", parrot.docker_usage_api_url
    stub_request(:get, url).to_return(body: [{ name: 'deb', ecosystem_url: "#{url}deb" }].to_json)
    stub_request(:get, "#{url}deb?per_page=1000").to_return(body: [
      { name: 'parrot/bash', downloads_count: 42 }, { name: 'devuan/bash', downloads_count: 7 },
      { name: 'debian/bash', downloads_count: 99 }, { name: 'bash', downloads_count: 100 }
    ].to_json)

    Package.update_docker_usages
    assert_equal 42, parrot.reload.docker_downloads_count
    assert_equal 7, devuan.reload.docker_downloads_count
  end

  test 'single-suite archives never request updates or security indexes' do
    load Rails.root.join('db/deb_seeds.rb')
    registry = Registry.find_by!(name: 'kali-rolling')
    Dir.mktmpdir do |dir|
      path = write_sources(dir, 'main', sources_entry('3.0.2'), :gz)
      empty = write_sources(dir, 'empty', '', :gz)
      registry.ecosystem_instance.components.each do |component|
        url = "#{registry.url}/#{component}/source/Sources.gz"
        registry.ecosystem_instance.expects(:download_and_cache).with(url, anything).returns(component == 'main' ? path : empty)
      end
      assert_equal ['openssl'], registry.all_package_names
    end
  end

  test 'configured distributions merge suites and scope source and binary lookups by distro' do
    load Rails.root.join('db/deb_seeds.rb')
    registry = Registry.find_by!(name: 'pureos-11')
    mirror = registry.metadata.fetch('mirror')
    Dir.mktmpdir do |dir|
      %w[crimson crimson-updates crimson-security].each_with_index do |suite, index|
        path = write_sources(dir, suite, sources_entry("3.0.#{index}"), :xz)
        base = "#{mirror}/dists/#{suite}/main/source/Sources"
        registry.ecosystem_instance.stubs(:download_and_cache).with("#{base}.gz", "pureos-#{suite}-main").returns(nil)
        registry.ecosystem_instance.stubs(:download_and_cache).with("#{base}.xz", "pureos-#{suite}-main").returns(path)
      end
      assert_equal ['openssl'], registry.all_package_names
      registry.sync_package('openssl')
    end

    package = registry.packages.find_by!(name: 'openssl')
    assert_equal 3, package.versions.count
    version = package.versions.find_by!(number: '3.0.2')
    assert_equal "#{mirror}/pool/main/o/openssl/", version.registry_url
    assert_equal version, PurlVersionLookup.new(version.purl).call.version
    assert_equal version, PurlVersionLookup.new('pkg:deb/pureos/libssl3@3.0.2?arch=amd64').call.version
    assert_equal 'missing', PurlVersionLookup.new('pkg:deb/devuan/openssl@3.0.2').call.match_status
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

  test 'missing scan skips existing source packages with a null status' do
    @registry.packages.create!(name: 'openssl', ecosystem: 'debian', status: nil)
    @ecosystem.stubs(:all_package_names).returns(%w[openssl redis])

    assert_equal ['redis'], @registry.missing_package_names
  end

  test 'missing sync restores a removed source package and only the versions still published' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    historical = package.versions.create!(number: '3.0.19-1')
    current = package.versions.create!(number: '3.0.20-1')
    package.update!(status: 'removed', last_synced_at: Time.current)
    assert_equal 'removed', current.reload.status

    Dir.mktmpdir do |dir|
      release = write_sources(dir, 'release', sources_entry(current.number), :gz)
      empty = write_sources(dir, 'updates', '', :gz)
      security = write_sources(dir, 'security', sources_entry('3.0.22-1'), :xz)
      @ecosystem.stubs(:components).returns(['main'])
      @ecosystem.stubs(:download_sources).returns(release, empty, security)
      @registry.sync_missing_packages_async

      assert_equal 'active', package.reload[:status]
      assert_nil current.reload.status
      assert_equal 'removed', historical.reload.status
      assert_equal '3.0.22-1', package.latest_release_number
      assert_empty @registry.missing_package_names

      @registry.sync_package('openssl', force: true)
      assert_equal 'removed', historical.reload.status
      assert_equal %w[3.0.20-1 3.0.22-1], package.versions.active.order(:number).pluck(:number)
    end
  end

  test 'sync preserves each Go import path in package metadata' do
    entry = <<~ENTRY
      Package: docker.io
      Version: 26.1.5+dfsg1-9
      Go-Import-Path: github.com/docker/docker
          ,github.com/docker/cli
          ,github.com/moby/buildkit, github.com/moby/ipvs
    ENTRY
    Dir.mktmpdir do |dir|
      index = write_sources(dir, 'main', entry + "\n" + sources_entry('3.0.20-1'), :gz)
      suite = @ecosystem.suites.first
      @ecosystem.stubs(:suites).returns([suite])
      @ecosystem.stubs(:components).returns(['main'])
      @ecosystem.stubs(:download_sources).returns(index)
      @registry.sync_package('docker.io')
      @registry.sync_package('openssl')

      assert_equal %w[github.com/docker/docker github.com/docker/cli github.com/moby/buildkit github.com/moby/ipvs],
                   @registry.packages.find_by!(name: 'docker.io').metadata['go_import_paths']
      assert_not @registry.packages.find_by!(name: 'openssl').metadata.key?('go_import_paths')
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
        'bookworm-updates' => write_sources(dir, 'updates', '', :gz),
        'bookworm-security' => write_sources(dir, 'security', sources_entry('3.0.22-1~deb12u2', build_depends: 'debhelper-compat (= 13), perl:native',
                                                                            directory: 'pool/updates/main/o/openssl'), :xz)
      }
      @ecosystem.stubs(:components).returns(['main'])
      @ecosystem.stubs(:download_sources).with(has_entry(suite: 'bookworm'), 'main').returns(files['bookworm'])
      @ecosystem.stubs(:download_sources).with(has_entry(suite: 'bookworm-updates'), 'main').returns(files['bookworm-updates'])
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
      assert_equal %w[debhelper-compat perl], @ecosystem.dependencies_metadata('openssl', '3.0.22-1~deb12u2', pkg_metadata).map { |d| d[:package_name] }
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
    ecosystem.stubs(:system).with('wget', '-q', '-P', anything, anything, anything) do |_wget, _q, _p, dir, url|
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

  test 'a failed xz read rejects the component' do
    Dir.mktmpdir do |dir|
      xz = write_sources(dir, 'xz', sources_entry('3.0.22-1~deb12u2') * 200, :xz)
      File.truncate(xz, File.size(xz) - 40)

      assert_raises(Ecosystem::Deb::IncompleteSources) { @ecosystem.parse_sources(xz, 'main') }

      @ecosystem.stubs(:download_sources).returns(xz)
      assert_raises(Ecosystem::Deb::IncompleteSources) { @ecosystem.fetch_packages_for_component('main', suite: @ecosystem.suites.last) }
    end
  end

  test 'the hourly batch repairs existing versions, dependencies and maintainers from Sources' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian', last_synced_at: 2.months.ago)
    missing = @registry.packages.create!(name: 'retired', ecosystem: 'debian', last_synced_at: 2.months.ago)
    removed_version = missing.versions.create!(number: '1')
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

      assert_equal 'removed', missing.reload[:status]
      assert_equal 'removed', removed_version.reload.status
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

  test 'a missing security index leaves existing package data untouched until a complete retry' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian', last_synced_at: 2.months.ago, metadata: { priority: 'important' })
    synced_at = package.reload.last_synced_at
    main, security = @ecosystem.suites.values_at(0, 2)
    @ecosystem.stubs(:suites).returns([main, security])
    @ecosystem.stubs(:components).returns(['main'])
    Dir.mktmpdir do |dir|
      index = write_sources(dir, 'main', sources_entry('3.0.20-1'), :gz)
      fix = write_sources(dir, 'security', sources_entry('3.0.22-1'), :xz)
      @ecosystem.stubs(:download_sources).with(main, 'main').returns(index)
      @ecosystem.stubs(:download_sources).with(security, 'main').returns(nil, fix)
      stub_request(:get, "#{security[:mirror]}/dists/#{security[:suite]}/Release").to_return(body: "Components: updates/main\n")

      assert_raises(Ecosystem::Deb::IncompleteSources) { @registry.sync_package('openssl') }
      assert_equal synced_at, package.reload.last_synced_at
      assert_equal 'important', package.metadata['priority']
      assert_empty package.versions

      @registry.sync_package('openssl')
      assert_equal %w[3.0.20-1 3.0.22-1], package.versions.reload.order(:number).pluck(:number)
    end
  end

  test 'Ubuntu checks Release once for multiple absent components and missing names' do
    registry = Registry.create!(name: 'ubuntu-24.04', ecosystem: 'ubuntu', url: 'https://launchpad.net/ubuntu/noble', metadata: { codename: 'noble' })
    packages = %w[first second].map { |name| registry.packages.create!(name: name, ecosystem: 'ubuntu', last_synced_at: 2.months.ago) }
    suite = registry.ecosystem_instance.suites.first
    ubuntu = Ecosystem::Ubuntu.any_instance
    ubuntu.stubs(:suites).returns([suite])
    ubuntu.stubs(:components).returns(%w[main universe multiverse])
    Dir.mktmpdir do |dir|
      empty = write_sources(dir, 'empty', '', :gz)
      ubuntu.expects(:download_sources).with(suite, 'main').returns(empty).once
      %w[universe multiverse].each { |component| ubuntu.expects(:download_sources).with(suite, component).returns(nil).once }
      release = stub_request(:get, "#{suite[:mirror]}/dists/noble/Release").to_return(body: "Origin: Ubuntu\nComponents:\tmain  restricted\n")
      Registry.sync_in_batches_outdated
      assert_requested release, times: 1
      assert_equal %w[removed removed], packages.map { |pkg| pkg.reload[:status] }
    end
  end

  test 'a refresh without SHA256 retains a checksum only for the same archive' do
    package = @registry.packages.create!(name: 'openssl', ecosystem: 'debian')
    digest = "sha256-#{'a' * 64}"
    same, changed = %w[1 2].map do |number|
      package.versions.create!(number: number, integrity: digest, metadata: { source_files: { "openssl_#{number}.tar.xz" => 'a' * 64 } })
    end
    Dir.mktmpdir do |dir|
      entries = %w[1 2].zip(%w[xz gz]).map do |number, compression|
        sources_entry(number) + "Files:\n #{'b' * 32} 923 openssl_#{number}.tar.#{compression}\n"
      end
      index = write_sources(dir, 'main', entries.join("\n"), :gz)
      @ecosystem.stubs(:download_sources).returns(index)
      @registry.sync_package('openssl')
      assert_equal digest, same.reload.integrity
      assert_nil changed.reload.integrity
      assert_match(/\.tar\.gz\z/, changed.download_url)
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
