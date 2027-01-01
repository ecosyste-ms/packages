require 'test_helper'

class RpmTest < ActiveSupport::TestCase
  setup do
    @url = 'https://mirror.example/fedora'
    @registry = Registry.create!(name: 'fedora-44', url: @url, version: '44', ecosystem: 'rpm',
      metadata: { distro: 'fedora', repositories: { release: @url, updates: "#{@url}/updates" } })
    @rpm = @registry.ecosystem_instance
  end

  def rpm(name, version: '1.0', epoch: 0, arch: 'x86_64', url: '', provides: '')
    <<~XML
      <package type="rpm">
        <name>#{name}</name><arch>#{arch}</arch>
        <version epoch="#{epoch}" ver="#{version}" rel="2.fc44"/>
        <summary>Tools &amp; libraries</summary><url>#{url}</url>
        <checksum type="sha256">#{'a' * 64}</checksum>
        <time build="1760000000"/><size package="500"/>
        <location href="Packages/#{name}-#{version}-2.fc44.#{arch}.rpm"/>
        <format>
          <rpm:license>MIT</rpm:license>
          <rpm:sourcerpm>tool-kit-#{version}-2.fc44.src.rpm</rpm:sourcerpm>
          <rpm:provides>#{provides}</rpm:provides>
          <rpm:requires><rpm:entry name="python3dist(other)"/></rpm:requires>
        </format>
      </package>
    XML
  end

  def indexes(release, updates = release, formats: %w[gz gz], timestamps: [])
    Dir.mktmpdir do |dir|
      [@url, "#{@url}/updates"].zip([release, updates]).each_with_index do |(url, packages), i|
        format = formats.fetch(i)
        path = File.join(dir, "#{i}.#{format}")
        xml = %(<metadata xmlns="http://linux.duke.edu/metadata/common" xmlns:rpm="http://linux.duke.edu/metadata/rpm" packages="#{packages.size}">#{packages.join}</metadata>)
        if format == 'gz'
          Zlib::GzipWriter.open(path) { |gz| gz.write(xml) }
        else
          File.write("#{path}.xml", xml)
          system(format == 'xz' ? 'xz' : 'zstd', '-c', "#{path}.xml", out: path, exception: true)
        end
        checksum = Digest::SHA256.file(path).hexdigest
        href = "repodata/primary.xml.#{format}"
        stub_request(:get, "#{url}/repodata/repomd.xml").to_return(body: <<~XML)
          <repomd xmlns="http://linux.duke.edu/metadata/repo">
            <data type="primary"><checksum type="sha256">#{checksum}</checksum><location href="#{href}"/>
              #{"<timestamp>#{timestamps[i]}</timestamp>" if timestamps[i]}
            </data>
          </repomd>
        XML
        @rpm.stubs(:primary_file).with(url, href, checksum, Digest::SHA256).returns(path)
      end
      yield
    end
  end

  test 'daily sync restores a relisted build alongside the current epoch' do
    package = @registry.packages.create!(name: 'tool', ecosystem: 'rpm', last_synced_at: Time.current)
    old = package.versions.create!(number: '1.0-2.fc44', status: 'removed')
    package.versions.create!(number: '1:1.0-2.fc44')
    indexes([rpm('tool')], [rpm('tool', epoch: 1)]) do
      @registry.sync_missing_packages_async
      assert_nil old.reload.status
      assert_equal 2, package.versions.active.count
      @registry.expects(:sync_package).never
      @registry.sync_missing_packages_async
    end
  end

  test 'a retry uses the latest timestamp from the successful repositories only' do
    indexes([rpm('tool')], timestamps: [Time.utc(2026, 5, 9).to_i]) do
      stub_request(:get, "#{@url}/updates/repodata/repomd.xml").to_return(status: 503)
      assert_empty @registry.missing_package_names
      assert_equal 'failed', @registry.reload.metadata.dig('import_coverage', 'state')
    end
    indexes([rpm('tool')], timestamps: [Time.utc(2026, 5, 7).to_i, Time.utc(2026, 5, 6).to_i]) do
      assert_equal ['tool'], @registry.missing_package_names
      assert_equal '2026-05-07', @registry.reload.metadata.dig('import_coverage', 'index_date')
    end
  end

  test 'sync merges updates by RPM version, filters architectures and links binary builds to source' do
    old = rpm('tool-libs', version: '9')
    latest = rpm('tool-libs', epoch: 1, url: 'https://github.com/example/tool-kit.git')
    indexes([old, rpm('only32', arch: 'i686')], [old, latest, rpm('tool-data', arch: 'noarch')]) do
      assert_equal %w[tool-libs tool-data], @registry.all_package_names
      @registry.sync_all_packages
    end
    package = @registry.packages.find_by!(name: 'tool-libs')
    assert_equal 'Tools & libraries', package.description
    assert_equal 'tool-kit', package.metadata['source_name']
    assert_equal 'https://github.com/example/tool-kit', package.repository_url
    assert_equal 'homepage', package.metadata['upstream_repository_source']
    assert_equal '1:1.0-2.fc44', package.latest_release_number
    assert_equal 2, package.versions_count
    assert_equal "#{@url}/updates/Packages/tool-libs-1.0-2.fc44.x86_64.rpm", package.download_url
    assert_equal 'tool-kit-9-2.fc44.src.rpm', package.versions.find_by!(number: '9-2.fc44').metadata['sourcerpm']
    assert_equal 'pkg:rpm/fedora/tool-data@1.0-2.fc44?arch=noarch&distro=fedora-44', @registry.packages.find_by!(name: 'tool-data').latest_release_version.purl
  end

  test 'links crate subpackages and unambiguous provides to repositories in the default language registries' do
    %w[cargo pypi].each do |ecosystem|
      registry = Registry.create!(name: ecosystem, ecosystem: ecosystem, default: true, url: "https://#{ecosystem}.example")
      registry.packages.create!(name: 'Sample', ecosystem: ecosystem, metadata: { normalized_name: 'sample' }, repository_url: "https://github.com/example/#{ecosystem}")
    end
    pypi = Registry.find_by!(ecosystem: 'pypi')
    %w[other-lib other_lib].each do |name|
      pypi.packages.create!(name: name, ecosystem: 'pypi', metadata: { normalized_name: 'other-lib' },
        repository_url: "https://github.com/example/#{name}")
    end
    python = '<rpm:entry name="python3dist(sample)"/>'
    entries = [
      rpm('rust-sample-devel', url: 'https://crates.io/crates/Sample'),
      rpm('python3-sample', provides: python),
      rpm('conflict', url: 'https://pypi.org/project/Other.Lib/'),
      rpm('ambiguous', provides: python + '<rpm:entry name="python3dist(another)"/>'),
      rpm('go-devel', provides: '<rpm:entry name="golang(github.com/foo/bar/sub)"/>')
    ]
    indexes(entries) { @registry.sync_all_packages }
    packages = @registry.packages.index_by(&:name)
    assert_equal 'https://github.com/example/cargo', packages.fetch('rust-sample-devel').repository_url
    assert_equal 'https://github.com/example/pypi', packages.fetch('python3-sample').repository_url
    assert_equal 'https://github.com/foo/bar', packages.fetch('go-devel').repository_url
    assert_nil packages.fetch('conflict').repository_url
    assert_nil packages.fetch('ambiguous').repository_url
  end

  def cached_index(registry, base, entry, algorithm)
    Dir.mktmpdir do |dir|
      path = Pathname(dir).join("rpm-#{Digest::SHA256.hexdigest(registry.url)}")
      Zlib::GzipWriter.open(path) do |gz|
        gz.write(%(<metadata xmlns:rpm="http://linux.duke.edu/metadata/rpm" packages="1">#{entry}</metadata>))
      end
      registry.ecosystem_instance.stubs(:cache_directory).returns(Pathname(dir))
      stub_request(:get, "#{base}/repodata/repomd.xml").to_return(body: <<~XML)
        <repomd><data type="primary">
          <checksum type="#{algorithm}">#{Digest(algorithm.upcase).file(path).hexdigest}</checksum>
          <location href="repodata/primary.xml.gz"/>
        </data></repomd>
      XML
      yield path
    end
  end

  test 'Amazon Linux resolves the snapshot and keeps blob downloads independent of the mirror list' do
    list = 'https://cdn.amazonlinux.com/al2023/core/mirrors/latest/x86_64/mirror.list'
    registry = Registry.create!(name: 'amazonlinux-2023', ecosystem: 'rpm', version: '2023', url: list,
      metadata: { distro: 'amazonlinux', repositories: { core: list } })
    base = "https://cdn.amazonlinux.com/al2023/core/guids/#{'b' * 64}/x86_64"
    stub_request(:get, list).to_return(body: "https://example.org/other/\n#{base}/\n")
    entry = rpm('tool').sub('Packages/tool-1.0', '../../../../blobstore/abc/tool-1.0^git')
    cached_index(registry, base, entry, 'sha256') { registry.sync_package('tool') }

    version = registry.packages.find_by!(name: 'tool').versions.first!
    assert_equal 'https://cdn.amazonlinux.com/al2023/blobstore/abc/tool-1.0%5Egit-2.fc44.x86_64.rpm', version.download_url
  end

  test 'openSUSE verifies cached SHA-512 indexes and rejects an incorrect digest' do
    registry = Registry.create!(name: 'opensuse-tumbleweed', ecosystem: 'rpm', version: 'tumbleweed', url: "#{@url}/oss",
      metadata: { distro: 'opensuse', repositories: { oss: "#{@url}/oss" } })
    cached_index(registry, registry.url, rpm('tool'), 'sha512') do |path|
      assert_equal ['tool'], registry.all_package_names
      registry.sync_package('tool')
      assert_equal 'zypper install tool=1.0-2.fc44', registry.packages.first!.versions.first!.install_command
      File.write(path, 'corrupt')
      importer = Registry.find(registry.id).ecosystem_instance
      importer.stubs(:cache_directory).returns(path.dirname)
      stub_request(:get, "#{registry.url}/repodata/primary.xml.gz").to_return(body: 'invalid')
      assert_raises(Ecosystem::Rpm::InvalidIndex) { importer.all_package_names }
    end
  end

  test 'a checksum mismatch leaves the previous cached index intact' do
    Dir.mktmpdir do |dir|
      cached = Pathname(dir).join("rpm-#{Digest::SHA256.hexdigest(@url)}")
      File.write(cached, 'previous index')
      stub_request(:get, "#{@url}/repodata/repomd.xml").to_return(body: <<~XML)
        <repomd><data type="primary">
          <checksum type="sha256">#{'a' * 64}</checksum>
          <location href="repodata/primary.xml.gz"/>
        </data></repomd>
      XML
      stub_request(:get, "#{@url}/repodata/primary.xml.gz").to_return(body: 'invalid')
      @rpm.stubs(:cache_directory).returns(Pathname(dir))
      assert_raises(Ecosystem::Rpm::InvalidIndex) { @registry.all_package_names }
      assert_equal 'previous index', File.read(cached)
    end
  end

  test 'a complete index removes missing packages and restores returning ones' do
    missing = @registry.packages.create!(name: 'gone', ecosystem: 'rpm')
    returning = @registry.packages.create!(name: 'tool', ecosystem: 'rpm', status: 'removed')
    returning.versions.create!(number: '1.0-2.fc44', status: 'removed')
    indexes([rpm('tool')]) do
      @registry.sync_package('gone', force: true)
      @registry.sync_package('tool', force: true)
    end
    assert_equal 'removed', missing.reload.status
    assert_includes @registry.packages.active, returning
    assert_equal '1.0-2.fc44', returning.reload.latest_release_number
  end

  test 'daily sync retries an interrupted package and records coverage after importing' do
    interrupted = @registry.packages.create!(name: 'tool', ecosystem: 'rpm', status: 'active')
    indexes([rpm('tool'), rpm('more')]) do
      @registry.sync_missing_packages_async
      assert_not_nil interrupted.reload.last_synced_at
      assert_equal ['1.0-2.fc44'], interrupted.versions.pluck(:number)
    end
    snapshot = @registry.reload.metadata.fetch('import_coverage')
    assert_equal 2, snapshot['matched']
    assert_equal 0, snapshot['interrupted']
    assert_equal 0, snapshot['missing']
    assert_equal 2, @registry.versions_count
    assert_equal 2, @registry.active_packages_count
    assert_empty @registry.missing_package_names
    assert_requested :get, "#{@url}/repodata/repomd.xml", times: 1
  end

  test 'daily coverage keeps failed imports missing' do
    @registry.stubs(:sync_package).with('broken', force: false).raises('interrupted')
    indexes([rpm('broken')]) do
      capture_io { @registry.sync_missing_packages_async }
    end
    snapshot = @registry.reload.metadata.fetch('import_coverage')
    assert_equal 1, snapshot['missing']
    assert_equal 0, snapshot['interrupted']
    assert_equal 0, @registry.versions_count
  end

  test 'daily sync reports an interrupted import and warns when the retry fails' do
    @rpm.stubs(:versions_metadata).raises('interrupted')
    indexes([rpm('broken')]) do
      capture_io { @registry.sync_missing_packages_async }
      package = @registry.packages.find_by!(name: 'broken')
      assert_nil package.last_synced_at
      assert_empty package.versions
      assert_equal ['broken'], @registry.missing_package_names
      Rails.logger.expects(:warn).with { |message| message.include?('fedora-44') && message.include?('broken') }
      capture_io { @registry.sync_missing_packages_async }
    end
    snapshot = @registry.reload.metadata.fetch('import_coverage')
    assert_equal 1, snapshot['interrupted']
    assert_equal 1, snapshot['matched']
    assert_equal 0, snapshot['missing']
    assert_equal 0, snapshot['unlisted']
    assert_equal 0, @registry.versions_count
  end

  test 'sync reads zstd and xz primary indexes' do
    indexes([rpm('tool')], [rpm('more')], formats: %w[zst xz]) do
      assert_equal %w[tool more], @registry.all_package_names
    end
  end

  test 'a withdrawn update no longer wins version selection' do
    package = @registry.packages.create!(name: 'tool', ecosystem: 'rpm')
    withdrawn = package.versions.create!(number: '9-2.fc44', latest: true)
    indexes([rpm('tool')]) { @registry.sync_package('tool', force: true) }
    assert_equal 'removed', withdrawn.reload.status
    assert_equal '1.0-2.fc44', package.reload.latest_release_number
  end

  test 'registry sync continues after a failed mirror' do
    other = Registry.create!(name: 'other', url: 'https://example.org', ecosystem: 'rpm')
    scope = stub
    scope.stubs(:find_each).multiple_yields([@registry], [other])
    Registry.stubs(:frequently_synced).returns(scope)
    stub_request(:get, "#{@url}/repodata/repomd.xml").to_return(status: 503)
    other.expects(:sync_all_packages)
    Registry.sync_all_packages
  end

  test 'scheduled status checks leave RPM packages to the batch sync' do
    @registry.packages.create!(name: 'tool', ecosystem: 'rpm', last_synced_at: 6.weeks.ago)
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    CheckPackageStatusWorker.expects(:perform_async).never
    Package.check_statuses_async
  end

  test 'a failed updates index does not publish a partial release' do
    indexes([rpm('tool')]) do
      stub_request(:get, "#{@url}/updates/repodata/repomd.xml").to_return(status: 503)
      assert_raises(Ecosystem::Rpm::InvalidIndex) { @registry.sync_all_packages }
      assert_empty @registry.packages
    end
  end

  test 'docker usage matches the distribution and preserves plus signs' do
    package = @registry.packages.create!(name: 'libstdc++', namespace: 'fedora', ecosystem: 'rpm')
    assert_equal 'https://docker.ecosyste.ms/usage/rpm/fedora%2Flibstdc%2B%2B', package.docker_usage_url
    url = 'https://docker.ecosyste.ms/api/v1/usage/'
    stub_request(:get, url).to_return(body: [{ name: 'rpm', ecosystem_url: "#{url}rpm" }].to_json)
    stub_request(:get, "#{url}rpm?per_page=1000").to_return(body: [
      { name: 'fedora/libstdc++', downloads_count: 42 }, { name: 'centos/libstdc++', downloads_count: 7 }
    ].to_json)
    Package.update_docker_usages
    assert_equal 42, package.reload.docker_downloads_count
  end
end
