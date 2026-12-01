require "test_helper"

class DebVendorTest < ActiveSupport::TestCase
  setup do
    @debian = Registry.create!(name: 'debian-12', version: '12', url: 'https://packages.debian.org/bookworm', ecosystem: 'debian', metadata: { 'codename' => 'bookworm' })
    @pgdg = Registry.create!(name: 'pgdg-debian-12', version: '12', ecosystem: 'debian', url: 'https://apt.postgresql.org/pub/repos/apt/dists/bookworm-pgdg',
                             metadata: { 'vendor' => 'pgdg', 'codename' => 'bookworm', 'mirror' => 'https://apt.postgresql.org/pub/repos/apt',
                                         'suites' => ['bookworm-pgdg'], 'components' => ['main'] })
    @nginx = Registry.create!(name: 'nginx.org-ubuntu-24.04', version: '24.04', ecosystem: 'ubuntu', url: 'https://nginx.org/packages/ubuntu/dists/noble',
                              metadata: { 'vendor' => 'nginx', 'codename' => 'noble', 'mirror' => 'https://nginx.org/packages/ubuntu',
                                          'suites' => ['noble'], 'components' => ['nginx'],
                                          'upstream_repository_urls' => { 'nginx-module-njs' => 'https://github.com/nginx/njs' } })
  end

  test 'vendor registries read only their own suite and components' do
    assert @pgdg.vendor?
    assert_not @debian.vendor?
    assert_equal [{ mirror: 'https://nginx.org/packages/ubuntu', suite: 'noble' }], @nginx.ecosystem_instance.suites
    assert_equal ['nginx'], @nginx.ecosystem_instance.registry_components
    assert_equal %w[main contrib non-free non-free-firmware], @debian.ecosystem_instance.registry_components
    assert_equal 3, @debian.ecosystem_instance.suites.size
  end

  test 'indexes the vendor suite and component' do
    ecosystem = @nginx.ecosystem_instance
    Dir.mktmpdir do |dir|
      sources = File.join(dir, 'Sources.gz')
      Zlib::GzipWriter.open(sources) { |gz| gz.write("Package: nginx\nVersion: 1.28.0-1~noble\nBinary: nginx\nHomepage: https://nginx.org/\n") }
      ecosystem.expects(:download_sources).with({ mirror: 'https://nginx.org/packages/ubuntu', suite: 'noble' }, 'nginx').returns(sources)

      entry = ecosystem.packages_by_name.fetch('nginx')
      assert_equal '1.28.0-1~noble', entry[:version]
      assert_equal 'noble', entry[:suite]
      assert_equal 'nginx', entry.dig(:metadata, :component)
    end
  end

  test 'a vendor suite does not share the cache file of the distribution suite with the same name' do
    mariadb = Registry.new(name: 'mariadb-11.8-debian-13', version: '13', ecosystem: 'debian', url: 'https://deb.mariadb.org/11.8/debian/dists/trixie',
                           metadata: { 'vendor' => 'mariadb-11.8', 'codename' => 'trixie', 'mirror' => 'https://deb.mariadb.org/11.8/debian',
                                       'suites' => ['trixie'], 'components' => ['main'] }).ecosystem_instance
    debian = Registry.new(name: 'debian-13', version: '13', ecosystem: 'debian', metadata: { 'codename' => 'trixie' }).ecosystem_instance
    mariadb.expects(:download_and_cache).with('https://deb.mariadb.org/11.8/debian/dists/trixie/main/source/Sources.gz', 'debian-mariadb-11.8-trixie-main').returns('/tmp/a')
    debian.expects(:download_and_cache).with('http://deb.debian.org/debian/dists/trixie/main/source/Sources.gz', 'debian-trixie-main').returns('/tmp/b')

    mariadb.download_sources(mariadb.suites.first, 'main')
    debian.download_sources(debian.suites.first, 'main')
  end

  test 'a vendor Release must list the configured component' do
    ecosystem = @nginx.ecosystem_instance
    stub_request(:get, 'https://nginx.org/packages/ubuntu/dists/noble/Release').to_return(status: 200, body: "Origin: nginx\nComponents: nginx\n")

    assert_equal ['nginx'], ecosystem.published_components(ecosystem.suites.first)
  end

  test 'a vendor Release without the configured component is incomplete' do
    ecosystem = @nginx.ecosystem_instance
    stub_request(:get, 'https://nginx.org/packages/ubuntu/dists/noble/Release').to_return(status: 200, body: "Components: main\n")

    assert_raises(Ecosystem::Deb::IncompleteSources) { ecosystem.published_components(ecosystem.suites.first) }
  end

  test 'vendor purls name the repository and registry urls point at the vendor pool' do
    package = @pgdg.packages.create!(name: 'postgresql-15', ecosystem: 'debian', metadata: { 'directory' => 'pool/main/p/postgresql-15' })
    ecosystem = @pgdg.ecosystem_instance

    assert_equal 'pkg:deb/debian/postgresql-15?arch=source&distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt', ecosystem.purl(package)
    assert_equal 'https://apt.postgresql.org/pub/repos/apt/pool/main/p/postgresql-15/', ecosystem.registry_url(package)
    assert_nil ecosystem.documentation_url(package)
    assert_equal 'https://tracker.debian.org/pkg/postgresql-15', @debian.ecosystem_instance.registry_url(package)
  end

  test 'vendor packages fall back to the upstream repository listed for the registry' do
    metadata = @nginx.ecosystem_instance.map_package_metadata(name: 'nginx-module-njs', homepage: 'https://nginx.org/', metadata: { component: 'nginx' })[:metadata]
    assert_equal 'https://github.com/nginx/njs', metadata[:upstream_repository_url]
    assert_equal 'registry', metadata[:upstream_repository_source]

    from_homepage = @nginx.ecosystem_instance.map_package_metadata(name: 'nginx-module-njs', homepage: 'https://github.com/nginx/njs-fork', metadata: {})[:metadata]
    assert_equal 'homepage', from_homepage[:upstream_repository_source]
  end

  test 'the upstream repository worker skips sources.debian.org for vendor packages' do
    package = @pgdg.packages.create!(name: 'pgbouncer', ecosystem: 'debian', repository_url: 'https://salsa.debian.org/postgresql/pgbouncer')

    assert_equal ['https://salsa.debian.org/postgresql/pgbouncer/-/raw/HEAD/debian/copyright'],
                 @pgdg.ecosystem_instance.packaging_file_urls(package, '1.24.1-1.pgdg120+1', 'debian/copyright')
    assert_match %r{\Ahttps://sources\.debian\.org/}, @debian.ecosystem_instance.packaging_file_urls(package, '1.18.0-1', 'debian/copyright').first
  end
end
