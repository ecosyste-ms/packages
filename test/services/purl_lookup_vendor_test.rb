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

  test 'a vendor build is not reported as published by the distribution' do
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12').match_status
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-client-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12').match_status
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1').match_status
    assert_equal 'matched', lookup('pkg:deb/debian/postgresql-15@15.3-0%2Bdeb12u1?distro=debian-12').match_status
  end

  test 'a purl naming the vendor repository finds the vendor build' do
    result = lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?arch=amd64&distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt')

    assert_equal 'matched', result.match_status
    assert_equal @vendor_build, result.version
  end

  test 'the vendor repository still respects the distro release' do
    assert_equal 'missing', lookup('pkg:deb/debian/postgresql-15@15.3-1.pgdg120%2B1?distro=debian-13&repository_url=https://apt.postgresql.org/pub/repos/apt').match_status
    assert_equal [@pgdg.id], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15?distro=debian-12&repository_url=https://apt.postgresql.org/pub/repos/apt/')).registry_ids
  end

  test 'distribution purls without qualifiers leave vendor registries out' do
    assert_equal [@debian.id], PurlLookupResolver.new(Purl.parse('pkg:deb/debian/postgresql-15')).registry_ids
  end
end
