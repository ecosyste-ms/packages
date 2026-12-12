require "test_helper"

class PurlLookupVendorTest < ActiveSupport::TestCase
  setup do
    @debian = Registry.create!(name: 'debian-12', version: '12', url: 'https://packages.debian.org/bookworm', ecosystem: 'debian', metadata: { 'codename' => 'bookworm' })
    @pgdg = Registry.create!(name: 'pgdg-debian-12', version: '12', ecosystem: 'debian', url: 'https://apt.postgresql.org/pub/repos/apt/dists/bookworm-pgdg',
                             metadata: { 'vendor' => 'pgdg', 'codename' => 'bookworm', 'mirror' => 'https://apt.postgresql.org/pub/repos/apt',
                                         'suites' => ['bookworm-pgdg'], 'components' => ['main'] })
    @pgdg13 = Registry.create!(name: 'pgdg-debian-13', version: '13', ecosystem: 'debian', url: 'https://apt.postgresql.org/pub/repos/apt/dists/trixie-pgdg',
                               metadata: { 'vendor' => 'pgdg', 'codename' => 'trixie', 'mirror' => 'https://apt.postgresql.org/pub/repos/apt',
                                           'suites' => ['trixie-pgdg'], 'components' => ['main'] })
    @debian.packages.create!(name: 'postgresql-15', ecosystem: 'debian', metadata: { 'binary' => 'postgresql-15, postgresql-client-15' })
            .versions.create!(number: '15.3-0+deb12u1', registry: @debian)
    @vendor_build = @pgdg.packages.create!(name: 'postgresql-15', ecosystem: 'debian', metadata: { 'binary' => 'postgresql-15, postgresql-client-15' })
                         .versions.create!(number: '15.3-1.pgdg120+1', registry: @pgdg, metadata: { 'binary' => 'postgresql-15, postgresql-client-15' })
  end

  def lookup(purl)
    PurlVersionLookup.new(purl).call
  end

  test 'a version the distribution published resolves to the distribution, not the vendor' do
    @pgdg.packages.find_by!(name: 'postgresql-15').versions.create!(number: '15.3-0+deb12u1', registry: @pgdg)

    result = lookup('pkg:deb/debian/postgresql-15@15.3-0%2Bdeb12u1?distro=debian-12')

    assert_equal 'matched', result.match_status
    assert_equal @debian, result.version.package.registry
  end

  test 'a version only a vendor published resolves to the vendor without a repository_url' do
    result = lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12')

    assert_equal 'matched', result.match_status
    assert_equal @vendor_build, result.version
    assert @vendor_build.package.registry.vendor?
  end

  test 'a vendor binary package resolves through the vendor source package' do
    assert_equal @vendor_build, lookup('pkg:deb/debian/postgresql-client-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12').version
    assert_equal @vendor_build, lookup('pkg:deb/debian/postgresql-client-15@15.3-1.pgdg120%2B1?distro=debian-12&upstream=postgresql-15').version
  end

  test 'a version nobody published for the release is missing' do
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.9-1.example1?distro=debian-12').match_status
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?distro=debian-13').match_status
  end

  test 'a purl naming the vendor repository only searches that repository' do
    result = lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt')
    assert_equal @vendor_build, result.version

    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.3-0%2Bdeb12u1?distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt').match_status
  end

  test 'registry groups put the distribution before vendor repositories of the same release' do
    assert_equal [[@debian.id], [@pgdg.id]], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15?distro=debian-12')).registry_id_groups
    assert_equal [[@debian.id], [@pgdg.id, @pgdg13.id]], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15')).registry_id_groups
    assert_equal [[@pgdg.id]], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15?distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt/')).registry_id_groups
    assert_equal [@debian.id], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15')).registry_ids
  end

  test 'other ecosystems have a single registry group' do
    Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')

    assert_equal 1, PurlLookupResolver.new(Purl.parse('pkg:cargo/rand')).registry_id_groups.size
  end
end
