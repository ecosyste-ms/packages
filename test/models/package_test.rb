require "test_helper"

class PackageTest < ActiveSupport::TestCase
  context 'associations' do
    should belong_to(:registry)
    should have_many(:dependencies)
    should have_many(:versions)
  end

  context 'validations' do
    should validate_presence_of(:registry_id)
    should validate_presence_of(:name)
    should validate_presence_of(:ecosystem)
    should validate_uniqueness_of(:name).scoped_to(:registry_id)
  end

  test 'npm metadata cannot populate the upstream repository column' do
    registry = Registry.create!(name: 'npmjs.org', ecosystem: 'npm', url: 'https://registry.npmjs.org')
    package = registry.packages.create!(name: 'chalk', ecosystem: 'npm', metadata: {
      'upstream_repository_url' => 'https://github.com/chalk/chalk', 'upstream_repository_id' => 123
    })
    assert_nil package.reload.clickhouse_upstream_repository_id
  end

  test 'rejects names with path traversal segments' do
    registry = Registry.create(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    ['./../../../', '..', '../foo', 'foo/..', 'foo/../bar', './', 'foo/./bar'].each do |name|
      package = registry.packages.build(name: name, ecosystem: 'go')
      assert_not package.valid?, "expected #{name.inspect} to be invalid"
      assert_includes package.errors[:name], 'contains path traversal segments'
    end
  end

  test 'rejects new names with characters that are unsafe in a URL' do
    registry = Registry.create(name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage')
    ['aeson?x=1', 'aeson#x', 'aes%6Fn', 'aeson/', "aeson\n", "aeson\tx"].each do |name|
      package = registry.packages.build(name: name, ecosystem: 'hackage')
      assert_not package.valid?, "expected #{name.inspect} to be invalid"
      assert_includes package.errors[:name], 'contains characters that are unsafe in a URL'
    end
  end

  test 'allows names with spaces, slashes and punctuation' do
    registry = Registry.create(name: 'reservoir.lean-lang.org', url: 'https://reservoir.lean-lang.org', ecosystem: 'lean')
    ['lean-ja/Lean by Example', '@scope/name', 'group:artifact', 'c++', 'github.com/pkg/errors'].each do |name|
      assert registry.packages.build(name: name, ecosystem: 'lean').valid?, "expected #{name.inspect} to be valid"
    end
  end

  test 'existing packages with URL unsafe names can still be saved' do
    registry = Registry.create(name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage')
    package = registry.packages.build(name: 'aeson?x=1', ecosystem: 'hackage')
    package.save!(validate: false)

    assert package.update(description: 'changed')
  end

  test 'allows names with dots that are not traversal segments' do
    registry = Registry.create(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    ['github.com/foo/bar', 'lodash.debounce', 'foo.bar/baz', '...ellipsis', 'a..b'].each do |name|
      package = registry.packages.build(name: name, ecosystem: 'go')
      assert package.valid?, "expected #{name.inspect} to be valid: #{package.errors.full_messages}"
    end
  end

  setup do
    @registry = Registry.create(default: true, name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @package = @registry.packages.create(name: 'foo', ecosystem: @registry.ecosystem, licenses: 'mit')
    @version = @package.versions.create(number: '1.0.0', published_at: 1.month.ago)
    @version2 = @package.versions.create(number: '2.0.0', published_at: 1.week.ago)
  end

  test 'sort_order restricts usage and popularity metrics to descending order' do
    Package::DESCENDING_ONLY_SORTS.each do |sort|
      error = assert_raises(Package::UnsupportedSortDirection) do
        Package.sort_order(sort: sort, order: 'asc')
      end
      assert_equal "#{sort} only supports descending order", error.message
    end
  end

  test 'sort_order identifies a descending-only fallback as the default sort' do
    error = assert_raises(Package::UnsupportedSortDirection) do
      Package.sort_order(sort: 'invalid', order: 'asc', default: 'downloads')
    end

    assert_equal 'the default downloads sort only supports descending order', error.message
  end

  test 'sort_order uses descending nulls last ordering for nullable metrics' do
    sql = Package.order(Package.sort_order(sort: 'downloads', order: 'desc')).to_sql

    assert_includes sql, 'ORDER BY downloads DESC NULLS LAST'
  end

  test 'sort_order omits null ordering for updated_at' do
    ascending_sql = Package.order(Package.sort_order(sort: 'updated_at', order: 'asc')).to_sql
    descending_sql = Package.order(Package.sort_order(sort: 'updated_at', order: 'desc')).to_sql

    assert_includes ascending_sql, 'ORDER BY updated_at ASC'
    assert_includes descending_sql, 'ORDER BY updated_at DESC'
    refute_includes ascending_sql, 'NULLS LAST'
    refute_includes descending_sql, 'NULLS LAST'
  end

  test 'sort_order leaves docker downloads available in both directions' do
    sql = Package.order(Package.sort_order(sort: 'docker_downloads_count', order: 'asc')).to_sql

    assert_includes sql, 'ORDER BY docker_downloads_count ASC NULLS LAST'
  end

  test 'registry metric sort indexes use descending nulls last ordering' do
    index_names = %w[
      index_packages_on_registry_downloads_desc
      index_packages_on_registry_dependent_packages_desc
      index_packages_on_registry_dependent_repos_desc
      index_packages_on_registry_stargazers_desc
      index_packages_on_registry_forks_desc
    ]
    definitions = ActiveRecord::Base.connection.select_rows(<<~SQL).to_h
      SELECT indexname, indexdef
      FROM pg_indexes
      WHERE tablename = 'packages'
        AND indexname IN (#{index_names.map { |name| ActiveRecord::Base.connection.quote(name) }.join(', ')})
    SQL

    assert_equal index_names.sort, definitions.keys.sort
    definitions.each_value do |definition|
      assert_includes definition, 'DESC NULLS LAST'
    end
  end

  test 'update_details' do
    @package.expects(:normalize_licenses).returns(true)
    @package.expects(:set_latest_release_published_at).returns(true)
    @package.expects(:set_latest_release_number).returns(true)
    @package.update_details
  end

  test 'update_details repairs latest flags without rewriting versions already marked false' do
    @version.update!(latest: false)
    @version2.update!(latest: true)
    @package.versions.create!(number: '2.1.0', published_at: 2.days.ago, latest: nil)
    @package.versions.create!(number: '3.0.0', published_at: 1.day.ago, latest: true)

    # PostgreSQL changes ctid even when an update writes the same value.
    assert_no_changes -> { Version.where(id: @version.id).pick(Arel.sql('ctid::text')) } do
      @package.update_details
    end

    assert_equal [false, false, false, true], @package.versions.order(:number).pluck(:latest)
  end

  test 'normalize_licenses' do
    @package.normalize_licenses
    assert_equal @package.normalized_licenses, ["MIT"]
  end

  test 'spdx_ids does not match other to GPL' do
    assert_equal [], LicenseNormalization.spdx_ids('other')
  end

  test 'spdx_ids does not match unknown to any license' do
    assert_equal [], LicenseNormalization.spdx_ids('unknown')
  end

  test 'normalize_licenses returns Other for unrecognized license strings' do
    package = @registry.packages.create(name: 'test_other', ecosystem: @registry.ecosystem, licenses: 'other')
    package.normalize_licenses
    assert_equal ["Other"], package.normalized_licenses
  end

  test 'normalize_licenses handles compound OR licenses' do
    package = @registry.packages.create(name: 'test_or', ecosystem: @registry.ecosystem, licenses: 'Apache-2.0 OR BSD-3-Clause')
    package.normalize_licenses
    assert_equal ["Apache-2.0", "BSD-3-Clause"], package.normalized_licenses
  end

  test 'normalize_licenses handles compound AND licenses' do
    package = @registry.packages.create(name: 'test_and', ecosystem: @registry.ecosystem, licenses: 'Apache-2.0 AND MIT')
    package.normalize_licenses
    assert_equal ["Apache-2.0", "MIT"], package.normalized_licenses
  end

  test 'normalize_licenses handles parenthesized compound licenses' do
    package = @registry.packages.create(name: 'test_parens', ecosystem: @registry.ecosystem, licenses: '(Apache-2.0 OR BSD-3-Clause)')
    package.normalize_licenses
    assert_equal ["Apache-2.0", "BSD-3-Clause"], package.normalized_licenses
  end

  test 'normalize_licenses parses valid SPDX expressions directly' do
    package = @registry.packages.create(name: 'test_spdx', ecosystem: @registry.ecosystem, licenses: 'EPL-2.0 OR GPL-2.0 WITH Classpath-exception-2.0')
    package.normalize_licenses
    assert_equal ["EPL-2.0", "GPL-2.0"], package.normalized_licenses
  end

  test 'normalize_licenses handles license names containing commas' do
    package = @registry.packages.create(name: 'test_comma', ecosystem: @registry.ecosystem, licenses: 'GNU General Public License, version 2 with the GNU Classpath Exception')
    package.normalize_licenses
    assert_equal ["GPL-2.0-with-classpath-exception"], package.normalized_licenses
  end

  test 'normalize_licenses ignores orphaned version fragments' do
    package = @registry.packages.create(name: 'test_ver', ecosystem: @registry.ecosystem, licenses: 'Some License, Version 2.0')
    package.normalize_licenses
    assert_not_includes package.normalized_licenses, "libpng-2.0"
  end

  test 'normalize_licenses still handles Apache License, Version 2.0' do
    package = @registry.packages.create(name: 'test_apache', ecosystem: @registry.ecosystem, licenses: 'Apache License, Version 2.0')
    package.normalize_licenses
    assert_equal ["Apache-2.0"], package.normalized_licenses
  end

  test 'normalize_licenses maps ASF and ASL short names to Apache-2.0' do
    ['ASF 2.0', 'ASF2.0', 'ASF-2.0', 'ASL 2', 'AL 2.0'].each do |licenses|
      package = Package.new(licenses: licenses)
      package.normalize_licenses
      assert_equal ['Apache-2.0'], package.normalized_licenses, licenses
    end
  end

  test 'normalize_licenses uses the exact SPDX id for short names followed by a version' do
    { 'Apache 2.0' => 'Apache-2.0', 'EPL 2.0' => 'EPL-2.0', 'MPL 1.1' => 'MPL-1.1', 'CC0 1.0' => 'CC0-1.0',
      'Artistic 2.0' => 'Artistic-2.0', 'EUPL 1.2' => 'EUPL-1.2' }.each do |licenses, expected|
      package = Package.new(licenses: licenses)
      package.normalize_licenses
      assert_equal [expected], package.normalized_licenses, licenses
    end
  end

  test 'normalize_licenses keeps the classpath exception in GPL2 w/ CPE' do
    package = Package.new(licenses: 'CDDL 1.1,GPL2 w/ CPE')
    package.normalize_licenses
    assert_equal ['CDDL-1.1', 'GPL-2.0-with-classpath-exception'], package.normalized_licenses
  end

  test 'normalize_licenses maps the Eclipse Distribution License to BSD-3-Clause' do
    ['Eclipse Distribution License - v 1.0', 'Eclipse Distribution License v1.0', 'EDL 1.0', 'EDL v1.0'].each do |licenses|
      package = Package.new(licenses: licenses)
      package.normalize_licenses
      assert_equal ['BSD-3-Clause'], package.normalized_licenses, licenses
    end
  end

  test 'normalize_licenses does not map other Eclipse Distribution License versions to BSD-3-Clause' do
    ['EDL v11.0', 'EDL 2.1.0'].each do |licenses|
      package = Package.new(licenses: licenses)
      package.normalize_licenses
      assert_not_includes package.normalized_licenses, 'BSD-3-Clause', licenses
    end
  end

  test 'normalize_licenses still splits slash separated licenses' do
    package = Package.new(licenses: 'MIT/Apache-2.0')
    package.normalize_licenses
    assert_equal ['MIT', 'Apache-2.0'], package.normalized_licenses
  end

  test 'license_expression keeps the SPDX expression' do
    package = Package.new(ecosystem: 'pypi', licenses: '(Apache-2.0 OR BSD-3-Clause) AND PSF-2.0')
    assert_equal '(Apache-2.0 OR BSD-3-Clause) AND PSF-2.0', package.license_expression
  end

  test 'license_expression joins maven licenses with OR' do
    package = Package.new(ecosystem: 'maven', licenses: 'Eclipse Public License 2.0,GNU General Public License, version 2 with the GNU Classpath Exception')
    assert_equal 'EPL-2.0 OR GPL-2.0-only WITH Classpath-exception-2.0', package.license_expression
  end

  test 'license_expression falls back to the repository license' do
    package = Package.new(ecosystem: 'npm', repo_metadata: { 'license' => 'mit' })
    assert_equal 'MIT', package.license_expression
  end

  test 'set_latest_release_published_at' do
    @package.set_latest_release_published_at
    assert_equal @package.latest_release_published_at, @version2.published_at
  end

  test 'set_latest_release_number' do
    @package.set_latest_release_number
    assert_equal @package.latest_release_number, '2.0.0'
  end

  test 'update_details distinguishes stable, prerelease and yanked versions in a backfill' do
    package = @registry.packages.create!(name: 'backfill', ecosystem: 'rubygems')
    earliest = package.versions.create!(number: '1.0.0', published_at: 1.day.ago)
    stable = package.versions.create!(number: '2.0.0', published_at: 3.days.ago)
    package.versions.create!(number: '3.0.0.pre', published_at: 2.days.ago)
    package.versions.create!(number: '4.0.0', status: 'yanked', published_at: 4.days.ago)

    package.update_details

    assert_equal stable.number, package.reload.latest_release_number
    assert_equal [stable.number], package.versions.where(latest: true).pluck(:number)
    assert_equal '4.0.0', package.latest_published_release_number
    assert_equal earliest.published_at, package.first_release_published_at
  end

  test 'mixed version numbers keep the sorted endpoints when dates disagree with release order' do
    package = @registry.packages.create!(name: 'mixed', ecosystem: 'rubygems')
    package.versions.load
    %w[2.0.0 main 1.0.0].each_with_index do |number, index|
      package.versions.build(number: number, published_at: Time.utc(2025, 1, index + 1))
    end

    sorted = package.versions.sort
    assert_equal sorted.first.number, package.latest_published_version.number
    assert_equal sorted.last.number, package.first_version.number
  end

  test 'Clojars versions at and beyond the Vers length limit keep the sorted release order' do
    registry = Registry.create!(name: 'clojars.org', url: 'https://clojars.org', ecosystem: 'clojars')
    [256, 257].each do |length|
      package = registry.packages.create!(name: "example-#{length}", ecosystem: 'clojars')
      package.versions.load
      ['2.0.0', '3.0.0+'.ljust(length, 'a'), '1.0.0'].each_with_index do |number, index|
        package.versions.build(number: number, published_at: Time.utc(2025, 1, index + 1))
      end

      sorted = package.versions.sort
      assert_equal sorted.first.number, package.latest_version_from(package.versions.to_a).number
      assert_equal sorted.first.number, package.latest_published_version.number
      assert_equal sorted.last.number, package.first_version.number
    end
  end

  test 'set_latest_release_number follows the npm dist-tag latest' do
    registry = Registry.create(name: 'registry.npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create(name: 'fresh', ecosystem: 'npm', metadata: { 'dist-tags' => { 'latest' => '0.5.2' } })
    package.versions.create(number: '0.5.2', published_at: 6.years.ago)
    package.versions.create(number: '2.0.0', published_at: 2.months.ago)

    package.set_latest_release_number

    assert_equal '0.5.2', package.latest_release_number
  end

  test 'set_latest_release_number accepts two-component versions' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'pytz', ecosystem: 'pypi')
    package.versions.create(number: '2022.7.1', published_at: 3.years.ago)
    package.versions.create(number: '2026.4', published_at: 1.week.ago)

    package.set_latest_release_number

    assert_equal '2026.4', package.latest_release_number
  end

  test 'set_latest_published_release_number exposes the newest version when all versions are deprecated' do
    package = @registry.packages.create!(name: 'all-deprecated', ecosystem: 'rubygems')
    package.versions.create!(number: '1.0.0', published_at: 2.years.ago, status: 'deprecated')
    package.versions.create!(number: '2.0.0', published_at: 1.year.ago, status: 'deprecated')

    package.set_latest_published_release_number

    assert_nil package.latest_release_number
    assert_equal '2.0.0', package.latest_published_release_number
  end

  test 'set_latest_published_release_number keeps pointing at the active latest version for mixed packages' do
    package = @registry.packages.create!(name: 'mixed', ecosystem: 'rubygems')
    package.versions.create!(number: '1.0.0', published_at: 3.years.ago, status: 'deprecated')
    package.versions.create!(number: '2.0.0', published_at: 1.month.ago)

    package.set_latest_published_release_number
    package.set_latest_release_number

    assert_equal '2.0.0', package.latest_release_number
    assert_equal '2.0.0', package.latest_published_release_number
  end

  test 'set_latest_published_release_number stays nil for packages with no versions' do
    package = @registry.packages.create!(name: 'empty', ecosystem: 'rubygems')

    package.set_latest_published_release_number

    assert_nil package.latest_published_release_number
  end

  test 'set_latest_published_release_number skips opam archived versions' do
    registry = Registry.create!(name: 'opam.ocaml.org', url: 'https://opam.ocaml.org', ecosystem: 'opam')
    package = registry.packages.create!(name: 'archived-pkg', ecosystem: 'opam')
    package.versions.create!(number: '1.0.0', published_at: 2.years.ago, metadata: { 'archived' => true })
    package.versions.create!(number: '0.9.0', published_at: 3.years.ago)

    package.set_latest_published_release_number

    assert_equal '0.9.0', package.latest_published_release_number
  end

  test 'set_latest_release_published_at uses the newest version when all versions are deprecated' do
    package = @registry.packages.create!(name: 'all-deprecated', ecosystem: 'rubygems')
    package.versions.create!(number: '1.0.0', published_at: 2.years.ago, status: 'deprecated')
    newest = package.versions.create!(number: '2.0.0', published_at: 1.year.ago, status: 'deprecated')

    package.set_latest_release_published_at
    package.set_latest_release_number

    assert_equal newest.published_at, package.latest_release_published_at
    assert_nil package.latest_release_number
  end

  test 'set_latest_release_published_at keeps the active latest version for mixed packages' do
    package = @registry.packages.create!(name: 'mixed', ecosystem: 'rubygems')
    active = package.versions.create!(number: '1.0.0', published_at: 1.month.ago)
    package.versions.create!(number: '2.0.0', published_at: 1.week.ago, status: 'deprecated')

    package.set_latest_release_published_at

    assert_equal active.published_at, package.latest_release_published_at
  end

  test 'set_latest_release_published_at does not borrow a deprecated version date when the active latest is undated' do
    package = @registry.packages.create!(name: 'undated', ecosystem: 'rubygems')
    active = package.versions.create!(number: '1.0.0', published_at: nil)
    deprecated = package.versions.create!(number: '2.0.0', published_at: 1.week.ago, status: 'deprecated')

    package.set_latest_release_published_at

    assert_equal active.reload.published_at, package.latest_release_published_at
    assert_not_equal deprecated.published_at, package.latest_release_published_at
  end

  test 'set_latest_release_published_at falls back to updated_at for packages with no versions' do
    package = @registry.packages.create!(name: 'empty', ecosystem: 'rubygems')

    package.set_latest_release_published_at

    assert_equal package.updated_at, package.latest_release_published_at
  end

  test 'set_latest_release_published_at stays put across repeated syncs of an all-deprecated package' do
    package = @registry.packages.create!(name: 'deprecated-everywhere', ecosystem: 'rubygems')
    older = package.versions.create!(number: '0.11.29', published_at: Time.utc(2024, 6, 1), status: 'deprecated')

    2.times do
      travel 1.day
      Package.find(package.id).update_details
      assert_equal older.published_at, package.reload.latest_release_published_at
    end

    newest = package.versions.create!(number: '0.11.30', published_at: Time.utc(2025, 1, 28), status: 'deprecated')
    travel 1.day
    Package.find(package.id).update_details
    assert_equal newest.published_at, package.reload.latest_release_published_at
  end

  test 'set_latest_release_published_at uses the newest archived release when every opam release is archived' do
    registry = Registry.create!(name: 'opam.ocaml.org', url: 'https://opam.ocaml.org', ecosystem: 'opam')
    package = registry.packages.create!(name: 'all-archived', ecosystem: 'opam')
    package.versions.create!(number: '1.0.0', published_at: 3.years.ago, metadata: { 'archived' => true })
    newest = package.versions.create!(number: '2.0.0', published_at: 2.years.ago, metadata: { 'archived' => true })

    package.set_latest_release_published_at

    assert_equal newest.published_at, package.latest_release_published_at
  end

  test 'set_latest_release_published_at keeps matching latest_published_release_number when the newest opam release is archived' do
    registry = Registry.create!(name: 'opam.ocaml.org', url: 'https://opam.ocaml.org', ecosystem: 'opam')
    package = registry.packages.create!(name: 'partly-archived', ecosystem: 'opam')
    kept = package.versions.create!(number: '1.0.0', published_at: 3.years.ago, status: 'deprecated')
    package.versions.create!(number: '2.0.0', published_at: 2.years.ago, status: 'deprecated', metadata: { 'archived' => true })

    package.set_latest_release_published_at
    package.set_latest_published_release_number

    assert_equal kept.published_at, package.latest_release_published_at
    assert_equal '1.0.0', package.latest_published_release_number
  end

  test 'install_command' do
    assert_equal @package.install_command, 'gem install foo -s https://rubygems.org'
  end

  test 'repo_funding_links splits comma separated github usernames' do
    @package.update(
      repo_metadata: {
        'metadata' => {
          'funding' => {
            'github' => 'foo, bar, baz'
          }
        }
      }
    )

    assert_equal [
      'https://github.com/sponsors/foo',
      'https://github.com/sponsors/bar',
      'https://github.com/sponsors/baz'
    ], @package.repo_funding_links
  end

  test 'repo_funding_links handles github username arrays' do
    @package.update(
      repo_metadata: {
        'metadata' => {
          'funding' => {
            'github' => ['foo', 'bar']
          }
        }
      }
    )

    assert_equal [
      'https://github.com/sponsors/foo',
      'https://github.com/sponsors/bar'
    ], @package.repo_funding_links
  end

  test 'repo_funding_links limits github usernames to four' do
    @package.update(
      repo_metadata: {
        'metadata' => {
          'funding' => {
            'github' => 'foo, bar, baz, qux, quux'
          }
        }
      }
    )

    assert_equal [
      'https://github.com/sponsors/foo',
      'https://github.com/sponsors/bar',
      'https://github.com/sponsors/baz',
      'https://github.com/sponsors/qux'
    ], @package.repo_funding_links
  end

  test 'update_repo_metadata preserves its timestamp when the repository lookup is temporarily unavailable' do
    repository_url = 'https://github.com/example/example'
    previous_update = 2.days.ago
    @package.update!(repository_url: repository_url, repo_metadata_updated_at: previous_update)

    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: repository_url })
      .to_return(status: 500)

    error = assert_raises(EcosystemsApiClient::RequestError) do
      @package.update_repo_metadata
    end

    assert_equal 500, error.status
    assert_in_delta previous_update, @package.reload.repo_metadata_updated_at, 1.second
  end

  test 'update_repo_metadata treats an unsuccessful fallback request as no metadata' do
    repository_url = 'https://github.com/example/example'
    previous_update = 2.days.ago
    @package.update!(repository_url: repository_url, repo_metadata_updated_at: previous_update)

    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: repository_url })
      .to_return(status: 404)
    stub_request(:head, repository_url).to_return(status: 503)
    @package.stubs(:repo_metadata_fallback_addresses).returns(['192.0.2.1'])

    @package.update_repo_metadata

    assert_operator @package.reload.repo_metadata_updated_at, :>, previous_update
  end

  test 'update_repo_metadata treats a fallback connection failure as no metadata' do
    repository_url = 'https://retired.example.org/project'
    previous_update = 2.days.ago
    @package.update!(repository_url: repository_url, repo_metadata_updated_at: previous_update)

    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: repository_url })
      .to_return(status: 404)
    stub_request(:head, repository_url)
      .to_raise(Faraday::ConnectionFailed.new('Could not resolve hostname'))
    @package.stubs(:repo_metadata_fallback_addresses).returns(['192.0.2.1'])

    @package.update_repo_metadata

    assert_operator @package.reload.repo_metadata_updated_at, :>, previous_update
  end

  test 'fetch_repo_metadata does not request fallback urls at non-public addresses' do
    urls = %w[
      http://127.0.0.1/project http://localhost:3000/project http://[::1]/project http://[::ffff:127.0.0.1]/project
      http://0x7f.1/project http://2130706433/project http://0.0.0.0/project
      http://10.0.0.5/project http://172.16.0.1/project http://192.168.1.1/project
      http://169.254.169.254/latest/meta-data/ http://100.100.100.200/latest/meta-data/
      http://[fe80::1]/project http://[fd00::1]/project
    ]

    urls.each do |url|
      @package.repository_url = url
      stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
        .with(query: { url: url })
        .to_return(status: 404)

      assert_equal({}, @package.fetch_repo_metadata, url)
    end
    assert_not_requested :head, /.*/
  end

  test 'fetch_repo_metadata does not request a fallback host with both public and private addresses' do
    url = 'https://mixed.example.org/project'
    @package.repository_url = url
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: url })
      .to_return(status: 404)
    Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.ip('93.184.216.34'), Addrinfo.ip('10.0.0.5')])

    assert_equal({}, @package.fetch_repo_metadata)
    assert_not_requested :head, url
  end

  test 'fetch_repo_metadata connects to the address that was checked' do
    url = 'https://example.org/renamed'
    redirected_url = 'https://github.com/example/renamed'
    @package.repository_url = url
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: url })
      .to_return(status: 404)
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: redirected_url })
      .to_return(status: 200, body: { full_name: 'example/renamed' }.to_json, headers: { 'Content-Type' => 'application/json' })
    stub_request(:head, url).to_return(status: 301, headers: { 'Location' => redirected_url })
    Addrinfo.stubs(:getaddrinfo).returns([Addrinfo.ip('2606:2800:21f:cb07:6820:80da:af6b:8b2c'), Addrinfo.ip('93.184.216.34')])
    Net::HTTP.any_instance.expects(:ipaddr=).with('93.184.216.34')

    assert_equal 'example/renamed', @package.fetch_repo_metadata['full_name']
  end

  test 'fetch_repo_metadata does not request invalid fallback urls' do
    invalid_urls = [
      'git://git.coding.net/example/project.git',
      'git@example.org:example/project.git'
    ]
    @package.expects(:repo_metadata_fallback_addresses).never

    invalid_urls.each do |url|
      @package.repository_url = url
      stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
        .with(query: { url: url })
        .to_return(status: 404)

      assert_equal({}, @package.fetch_repo_metadata)
    end
  end

  test 'update_repo_metadata retries when the repository lookup cannot connect' do
    repository_url = 'https://github.com/example/example'
    previous_update = 2.days.ago
    @package.update!(repository_url: repository_url, repo_metadata_updated_at: previous_update)

    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: repository_url })
      .to_raise(Faraday::ConnectionFailed.new('Could not resolve hostname'))

    assert_raises(Faraday::ConnectionFailed) do
      @package.update_repo_metadata
    end

    assert_in_delta previous_update, @package.reload.repo_metadata_updated_at, 1.second
  end

  test 'update_repo_metadata retries when a redirected repository lookup is unavailable' do
    repository_url = 'https://example.org/renamed'
    redirected_url = 'https://github.com/example/renamed'
    previous_update = 2.days.ago
    @package.update!(repository_url: repository_url, repo_metadata_updated_at: previous_update)

    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: repository_url })
      .to_return(status: 404)
    stub_request(:head, repository_url)
      .to_return(status: 301, headers: { 'Location' => redirected_url })
    @package.stubs(:repo_metadata_fallback_addresses).returns(['192.0.2.1'])
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: redirected_url })
      .to_return(status: 500)

    error = assert_raises(EcosystemsApiClient::RequestError) do
      @package.update_repo_metadata
    end

    assert_equal 500, error.status
    assert_in_delta previous_update, @package.reload.repo_metadata_updated_at, 1.second
  end

  test 'repository metadata jobs reuse a successful owner lookup across repositories' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Package.any_instance.stubs(:ping_issues)
    Package.any_instance.stubs(:ping_commits)
    Package.any_instance.stubs(:update_issue_metadata)
    owner = stub_request(:get, 'https://repos.ecosyste.ms/api/v1/hosts/GitHub/owners/example')
      .to_return({ status: 503 }, { body: { login: 'example' }.to_json }, { body: { login: 'updated' }.to_json })
    packages = %w[one two three].map do |name|
      url = "https://github.com/example/#{name}"
      stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup').with(query: { url: url })
        .to_return(body: { full_name: "example/#{name}", host: { name: 'GitHub' }, owner: 'example' }.to_json)
      stub_request(:get, "https://repos.ecosyste.ms/api/v1/hosts/GitHub/repositories/example/#{name}/tags?per_page=1000")
        .to_return(body: '[]')
      @registry.packages.create!(name: name, ecosystem: @registry.ecosystem, repository_url: url)
    end

    worker = UpdateRepoMetadataWorker.new
    packages.each { |package| worker.perform(package.id) }
    assert_requested owner, times: 2
    assert_equal [nil, 'example', 'example'], packages.map { |package| package.reload.repo_metadata.dig('owner_record', 'login') }
    travel(6.minutes) { worker.perform(packages.first.id) }
    assert_equal 'updated', packages.first.reload.repo_metadata.dig('owner_record', 'login')
  end

  test 'update_repo_metadata stores a successful repository lookup and advances its timestamp' do
    previous_update = 2.days.ago
    metadata = {
      'full_name' => 'example/example',
      'host' => { 'name' => 'GitHub' }
    }
    @package.update!(repository_url: 'https://github.com/example/example', repo_metadata_updated_at: previous_update)
    @package.stubs(:fetch_repo_metadata).returns(metadata)
    @package.stubs(:fetch_tags).returns([])
    @package.stubs(:fetch_owner).returns(nil)
    @package.stubs(:ping_issues)
    @package.stubs(:ping_commits)
    @package.stubs(:update_issue_metadata)

    @package.update_repo_metadata

    assert_equal metadata.merge('tags' => []), @package.reload.repo_metadata
    assert_operator @package.repo_metadata_updated_at, :>, previous_update
  end

  test 'repo_metadata_refresh_batch selects old and never-refreshed packages within a bounded id range' do
    old_package = @registry.packages.create!(
      name: 'old-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/old',
      repo_metadata_updated_at: 2.months.ago
    )
    never_refreshed_package = @registry.packages.create!(
      name: 'missing-repo-metadata',
      ecosystem: @registry.ecosystem,
      homepage: 'https://github.com/example/missing'
    )
    @registry.packages.create!(
      name: 'fresh-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/fresh',
      repo_metadata_updated_at: Time.current
    )

    packages, next_cursor = Package.repo_metadata_refresh_batch(
      after_id: @package.id,
      batch_size: 400,
      scan_size: 100_000
    )

    assert_equal [old_package.id, never_refreshed_package.id], packages.map(&:id)
    assert_equal 0, next_cursor
  end

  test 'repo_metadata_refresh_batch resumes after the last selected package when the batch is full' do
    first_package = @registry.packages.create!(
      name: 'first-old-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/first',
      repo_metadata_updated_at: 2.months.ago
    )
    @registry.packages.create!(
      name: 'second-old-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/second',
      repo_metadata_updated_at: 2.months.ago
    )

    packages, next_cursor = Package.repo_metadata_refresh_batch(
      after_id: @package.id,
      batch_size: 1,
      scan_size: 100_000
    )

    assert_equal [first_package.id], packages.map(&:id)
    assert_equal first_package.id, next_cursor
  end

  test 'update_repo_metadata_async persists its scan cursor after enqueueing the batch' do
    package = @registry.packages.create!(
      name: 'queued-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/queued'
    )
    Package.stubs(:repo_metadata_refresh_batch).with(after_id: 123).returns([[package], 456])
    REDIS.expects(:get).with(Package::REPO_METADATA_REFRESH_CURSOR_KEY).returns('123')
    REDIS.expects(:set).with(Package::REPO_METADATA_REFRESH_CURSOR_KEY, 456)
    package.expects(:update_repo_metadata_async).with(wait: 0)

    Package.update_repo_metadata_async
  end

  test 'update_repo_metadata_async spreads the batch across the cron interval' do
    packages = 3.times.map do |index|
      @registry.packages.create!(
        name: "spread-repo-metadata-#{index}",
        ecosystem: @registry.ecosystem,
        repository_url: "https://github.com/example/spread-#{index}"
      )
    end
    Package.stubs(:repo_metadata_refresh_batch).returns([packages, 456])
    REDIS.stubs(:get).returns('123')
    REDIS.stubs(:set)

    packages.each_with_index do |package, index|
      package.expects(:update_repo_metadata_async).with(
        wait: index * Package::REPO_METADATA_REFRESH_INTERVAL
      )
    end

    Package.update_repo_metadata_async
  end

  test 'update_repo_metadata_async schedules a delayed worker when wait is given' do
    package = @registry.packages.create!(
      name: 'delayed-repo-metadata',
      ecosystem: @registry.ecosystem,
      repository_url: 'https://github.com/example/delayed'
    )
    UpdateRepoMetadataWorker.expects(:perform_in).with(2.5, package.id)

    package.update_repo_metadata_async(wait: 2.5)
  end

  test 'registry_url' do
    assert_equal @package.registry_url, 'https://rubygems.org/gems/foo'
  end

  test 'documentation_url' do
    assert_equal @package.documentation_url, "http://www.rubydoc.info/gems/foo/"
  end

  test 'purl' do
    assert_equal @package.purl, "pkg:gem/foo"
  end

  test 'Package.purl class method finds package by single purl' do
    result = Package.purl('pkg:gem/foo')
    assert_includes result, @package
  end

  test 'Package.purl class method finds packages by multiple purls' do
    bar_package = @registry.packages.create(name: 'bar', ecosystem: @registry.ecosystem)

    result = Package.purl(['pkg:gem/foo', 'pkg:gem/bar'])

    assert_includes result, @package
    assert_includes result, bar_package
  end

  test 'Package.purl class method returns none for empty array' do
    result = Package.purl([])
    assert_equal 0, result.count
  end

  test 'Package.purl class method skips invalid purls' do
    result = Package.purl(['pkg:gem/foo', 'invalid-purl'])
    assert_includes result, @package
  end

  test 'Package.purl class method resolves cocoapods subspec purls to the root pod' do
    cocoapods_registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    root = cocoapods_registry.packages.create(name: 'KSCrash', ecosystem: 'cocoapods')

    result = Package.purl(['pkg:cocoapods/KSCrash%2FReporting%2FFilters', 'pkg:cocoapods/KSCrash/Reporting'])

    assert_equal [root.id], result.pluck(:id)
  end

  test 'dependency_package_id resolves cocoapods subspecs within the owning registry' do
    registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org', ecosystem: 'cocoapods')
    root = registry.packages.create(name: 'Firebase', ecosystem: 'cocoapods')

    other = Registry.create(name: 'other-cocoapods', url: 'https://pods.example', ecosystem: 'cocoapods')
    other.packages.create(name: 'Firebase', ecosystem: 'cocoapods')
    other.packages.create(name: 'OtherPod', ecosystem: 'cocoapods')

    assert_equal root.id, Package.dependency_package_id(registry.id, 'cocoapods', 'Firebase/Analytics')
    assert_equal root.id, Package.dependency_package_id(registry.id, 'cocoapods', 'Firebase/Core/Nested')
    assert_nil Package.dependency_package_id(registry.id, 'cocoapods', 'firebase/Analytics')
    assert_nil Package.dependency_package_id(registry.id, 'cocoapods', 'OtherPod/Analytics')
  end

  test 'Package.purl class method preserves exact SwiftPM names' do
    swiftpm_registry = Registry.create(name: 'swiftpm', url: 'https://swiftpm.dev', ecosystem: 'swiftpm')
    package = swiftpm_registry.packages.create(name: 'github.com/groue/GRDB.swift', ecosystem: 'swiftpm')

    result = Package.purl('pkg:swift/github.com/groue/GRDB.swift')

    assert_equal [package.id], result.pluck(:id)
  end

  test 'Package.purl class method handles docker purl without namespace' do
    docker_registry = Registry.create(name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker')
    docker_package = docker_registry.packages.create(name: 'library/python', ecosystem: 'docker', namespace: 'library')

    result = Package.purl('pkg:docker/python')

    assert_includes result, docker_package
  end

  test 'Package.purl class method handles github purl via repository_url' do
    @package.update(repository_url: 'https://github.com/rails/rails')

    result = Package.purl('pkg:github/rails/rails')

    assert_includes result, @package
  end

  test 'Package.purl class method handles npm scoped packages' do
    npm_registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    scoped_package = npm_registry.packages.create(name: '@babel/core', ecosystem: 'npm', namespace: 'babel')

    result = Package.purl('pkg:npm/@babel/core')

    assert_includes result, scoped_package
  end

  test 'Package.purl class method handles mixed-ecosystem purls in one call' do
    npm_registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    npm_package = npm_registry.packages.create(name: 'react', ecosystem: 'npm')
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(name: 'requests', ecosystem: 'pypi', metadata: { 'normalized_name' => 'requests' })
    @package.update(repository_url: 'https://github.com/rails/rails')

    result = Package.purl(['pkg:npm/react', 'pkg:pypi/requests', 'pkg:gem/foo', 'pkg:github/rails/rails'])

    assert_includes result, npm_package
    assert_includes result, pypi_package
    assert_includes result, @package
    assert_equal 3, result.distinct.count
  end

  test 'Package.purl class method finds pypi package via normalized_name fallback' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(name: 'Foo_Bar.Baz', ecosystem: 'pypi', metadata: { 'normalized_name' => 'foo-bar-baz' })

    result = Package.purl(['pkg:pypi/FOO__bar.baz'])

    assert_includes result, pypi_package
  end

  test 'Package.purl class method returns pypi normalized matches even when an exact match exists elsewhere' do
    pypi_a = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_b = Registry.create(name: 'pypi-mirror', url: 'https://mirror.example/pypi', ecosystem: 'pypi')
    exact = pypi_a.packages.create(name: 'typing-extensions', ecosystem: 'pypi', metadata: { 'normalized_name' => 'typing-extensions' })
    underscored = pypi_b.packages.create(name: 'typing_extensions', ecosystem: 'pypi', metadata: { 'normalized_name' => 'typing-extensions' })

    result = Package.purl(['pkg:pypi/typing-extensions'])

    assert_includes result, exact
    assert_includes result, underscored
  end

  test 'sync_async enqueues SyncPackageByIdWorker' do
    @package.update(last_synced_at: 2.days.ago)
    SyncPackageByIdWorker.expects(:perform_async).with(@package.registry_id, @package.id).once
    @package.sync_async
  end

  test 'sync_async skips recently synced packages' do
    @package.update(last_synced_at: 1.hour.ago)
    SyncPackageByIdWorker.expects(:perform_async).never
    @package.sync_async
  end

  test 'check_statuses_async selects registry_id for the worker' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    @package.update!(last_synced_at: 6.weeks.ago, status: 'active')
    CheckPackageStatusWorker.expects(:perform_async).with(@registry.id, @package.id)
    Package.check_statuses_async
  end

  test 'scheduled checks revisit stale deprecated npm packages only when both dates are due' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    npm = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    packages = npm.packages.where(ecosystem: 'npm', status: 'deprecated')
    stale = packages.create!(name: 'stale', last_synced_at: 6.weeks.ago)
    unchecked = packages.create!(name: 'unchecked', last_synced_at: nil)
    packages.create!(name: 'checked', last_synced_at: 6.weeks.ago, last_status_checked_at: 1.day.ago)
    packages.create!(name: 'synced', last_synced_at: 1.day.ago)
    @package.update!(status: 'deprecated', last_synced_at: 6.weeks.ago)

    CheckPackageStatusWorker.expects(:perform_async).with(npm.id, stale.id)
    CheckPackageStatusWorker.expects(:perform_async).with(npm.id, unchecked.id)
    Package.check_statuses_async
  end

  test 'scheduled syncs and status checks leave the read-only deno registry alone' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    deno = Registry.create!(name: 'deno.land', url: 'https://deno.land/x', ecosystem: 'deno')
    deno.packages.create!(name: 'oak', ecosystem: 'deno', status: 'active', last_synced_at: 6.weeks.ago)
    CheckPackageStatusWorker.stubs(:perform_async)
    SyncPackageByIdWorker.stubs(:perform_async)
    CheckPackageStatusWorker.expects(:perform_async).with(deno.id, anything).never
    SyncPackageByIdWorker.expects(:perform_async).with(deno.id, anything).never

    Package.check_statuses_async
    Package.sync_least_recent_async

    assert_not_includes Registry.frequently_synced, deno
  end

  test 'check_statuses_async skips when default queue is backed up' do
    Sidekiq::Queue.expects(:new).with('default').returns(stub(size: 30_000))
    @package.update!(last_synced_at: 6.weeks.ago, status: 'active')
    CheckPackageStatusWorker.expects(:perform_async).never
    Package.check_statuses_async
  end

  test 'sync_least_recent_async skips when critical queue is backed up' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(20_000)
    SyncPackageByIdWorker.expects(:perform_async).never
    Package.sync_least_recent_async
  end

  test 'sync_least_recent_async excludes throttled registries' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    Registry.reset_throttle_cache
    throttled = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', metadata: { 'rate_limit' => 1 })
    stale_throttled = throttled.packages.create!(name: 'left-pad', ecosystem: 'npm', status: 'active', last_synced_at: 2.months.ago)
    stale_open = @registry.packages.create!(name: 'stale-gem', ecosystem: 'rubygems', status: 'active', last_synced_at: 2.months.ago)

    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, stale_open.id).once
    SyncPackageByIdWorker.expects(:perform_async).with(throttled.id, stale_throttled.id).never
    Package.sync_least_recent_async
  ensure
    Registry.reset_throttle_cache
  end

  test 'sync_async skips batch ecosystem packages' do
    batch_registry = Registry.create(name: 'nixpkgs-unstable', url: 'https://channels.nixos.org/nixos-unstable', ecosystem: 'nixpkgs', version: 'unstable')
    batch_package = batch_registry.packages.create(name: 'hello', ecosystem: 'nixpkgs', last_synced_at: 2.days.ago)
    SyncPackageByIdWorker.expects(:perform_async).never
    batch_package.sync_async
  end

  test 'status reader returns nil for active packages' do
    @package.update_column(:status, 'active')
    assert_nil @package.reload.status
  end

  test 'status reader returns nil for nil status' do
    @package.update_column(:status, nil)
    assert_nil @package.reload.status
  end

  test 'status reader returns removed for removed packages' do
    @package.update_column(:status, 'removed')
    assert_equal 'removed', @package.reload.status
  end

  test 'updating package status to removed marks versions removed' do
    @package.update!(status: 'removed')

    assert_equal ['removed'], @package.versions.reload.pluck(:status).uniq
  end

  test 'updating package status to another inactive status does not mark versions removed' do
    @version.update!(status: 'yanked')

    @package.update!(status: 'unpublished')

    assert_equal ['yanked', nil], @package.versions.order(:number).pluck(:status)
  end

  test 'check_status sets active when ecosystem returns nil' do
    @package.registry.ecosystem_instance.expects(:check_status).with(@package).returns(nil)
    @package.check_status
    assert_equal 'active', @package.read_attribute(:status)
    assert_not_nil @package.last_status_checked_at
  end

  test 'check_status sets removed when ecosystem returns removed' do
    @package.registry.ecosystem_instance.expects(:check_status).with(@package).returns('removed')
    @package.check_status
    assert_equal 'removed', @package.read_attribute(:status)
    assert_not_nil @package.last_status_checked_at
  end

  test 'scheduled checks wait five weeks after a status check or sync' do
    Sidekiq::Queue.any_instance.stubs(:size).returns(0)
    @package.update!(status: 'active', last_synced_at: 2.months.ago)
    @package.registry.ecosystem_instance.expects(:check_status).with(@package).returns(nil)
    @package.check_status

    CheckPackageStatusWorker.expects(:perform_async).never
    Package.check_statuses_async
    travel 6.weeks do
      @package.update!(last_synced_at: 1.day.ago)
      Package.check_statuses_async
    end
    travel 12.weeks do
      CheckPackageStatusWorker.expects(:perform_async).with(@registry.id, @package.id)
      Package.check_statuses_async
    end
  end

  test 'an inconclusive status check records the attempt without changing status or sync time' do
    @package.update_columns(status: 'deprecated', last_synced_at: 2.months.ago)
    synced_at = @package.reload.last_synced_at
    @package.registry.ecosystem_instance.expects(:check_status).with(@package).returns(false)
    @package.check_status
    assert_equal 'deprecated', @package.reload.read_attribute(:status)
    assert_equal synced_at, @package.last_synced_at
    assert_operator @package.last_status_checked_at, :>, 1.minute.ago
  end

  test 'dependent_packages returns packages that depend on this package' do
    dependent = @registry.packages.create(name: 'bar', ecosystem: @registry.ecosystem)
    dep_version = dependent.versions.create(number: '1.0.0')
    dep_version.dependencies.create(package_id: @package.id, package_name: 'foo', ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    result = @package.dependent_packages
    assert_includes result, dependent
  end

  test 'latest_dependent_packages only includes packages with latest version dependency' do
    dependent = @registry.packages.create(name: 'bar', ecosystem: @registry.ecosystem)
    old_version = dependent.versions.create(number: '1.0.0', latest: false)
    old_version.dependencies.create(package_id: @package.id, package_name: 'foo', ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    assert_empty @package.latest_dependent_packages

    new_version = dependent.versions.create(number: '2.0.0', latest: true)
    new_version.dependencies.create(package_id: @package.id, package_name: 'foo', ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    assert_includes @package.latest_dependent_packages, dependent
  end

  test 'dependent_package_kinds groups by dependency kind' do
    dependent = @registry.packages.create(name: 'bar', ecosystem: @registry.ecosystem)
    dep_version = dependent.versions.create(number: '1.0.0')
    dep_version.dependencies.create(package_id: @package.id, package_name: 'foo', ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')
    dep_version.dependencies.create(package_id: @package.id, package_name: 'foo', ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'development')

    kinds = @package.dependent_package_kinds
    assert_equal 1, kinds['runtime']
    assert_equal 1, kinds['development']
  end

  test 'with_advisories scope' do
    package_with_advisories = @registry.packages.create(name: 'bar', ecosystem: @registry.ecosystem, advisories: [{ 'id' => 'CVE-2024-1234' }])
    package_without_advisories = @registry.packages.create(name: 'baz', ecosystem: @registry.ecosystem, advisories: [])

    results = Package.with_advisories

    assert_includes results, package_with_advisories
    refute_includes results, package_without_advisories
    refute_includes results, @package
  end

  test 'as_live_event_json includes API fields' do
    json = @package.as_live_event_json

    assert_equal 'foo', json['name']
    assert_equal 'rubygems', json['ecosystem']
    assert_equal 'pkg:gem/foo', json['purl']
    assert_equal 'https://rubygems.org/gems/foo', json['registry_url']
    assert_equal 'gem install foo -s https://rubygems.org', json['install_command']
    assert json.key?('description')
    assert json.key?('repository_url')
    assert json.key?('latest_release_number')
    assert json.key?('status')
    refute json.key?('maintainers')
    refute json.key?('repo_metadata')
  end

  test 'live_event_payload for package.created' do
    payload = @package.live_event_payload(event: 'package.created')

    assert_equal 'package.created', payload[:event]
    assert_equal 'rubygems.org', payload[:registry]
    assert_equal 'https://packages.ecosyste.ms/api/v1/registries/rubygems.org', payload[:registry_url]
    assert_equal 'https://packages.ecosyste.ms/api/v1/registries/rubygems.org/packages/foo', payload[:package_url]
    assert_equal 'foo', payload[:package]['name']
    assert_equal 'pkg:gem/foo', payload[:package]['purl']
    refute payload.key?(:version)
  end

  test 'live_event_payload for version.created' do
    payload = @package.live_event_payload(event: 'version.created', version: @version)

    assert_equal 'version.created', payload[:event]
    assert_equal 'https://packages.ecosyste.ms/api/v1/registries/rubygems.org/packages/foo', payload[:package_url]
    assert_equal 'https://packages.ecosyste.ms/api/v1/registries/rubygems.org/packages/foo/versions/1.0.0', payload[:version_url]
    assert_equal 'foo', payload[:package]['name']
    assert_equal '1.0.0', payload[:version]['number']
    assert_equal 'pkg:gem/foo@1.0.0', payload[:version]['purl']
    assert payload[:version].key?('published_at')
    assert payload[:version].key?('download_url')
  end

  test 'live_event_payload encodes package name in url' do
    npm = Registry.create(default: true, name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    pkg = npm.packages.create(name: '@scope/pkg', ecosystem: 'npm')

    assert_equal 'https://packages.ecosyste.ms/api/v1/registries/npmjs.org/packages/%40scope%2Fpkg',
                 pkg.live_event_payload(event: 'package.created')[:package_url]
  end

  test 'emit_new_package_event calls LiveEvent.emit' do
    LiveEvent.stubs(:enabled?).returns(true)
    LiveEvent.expects(:emit).with(has_entry(:event, 'package.created'))
    @package.emit_new_package_event
  end

  test 'emit_new_package_event does nothing when LiveEvent disabled' do
    LiveEvent.stubs(:enabled?).returns(false)
    LiveEvent.expects(:emit).never
    @package.emit_new_package_event
  end

  test 'emit_new_version_events calls LiveEvent.emit with one event per version' do
    LiveEvent.stubs(:enabled?).returns(true)
    LiveEvent.expects(:emit).with do |events|
      events.length == 2 &&
        events.all? { |e| e[:event] == 'version.created' } &&
        events.map { |e| e[:version]['number'] } == ['1.0.0', '2.0.0']
    end
    @package.emit_new_version_events([@version, @version2])
  end

  test 'emit_new_version_events does nothing with empty array' do
    LiveEvent.stubs(:enabled?).returns(true)
    LiveEvent.expects(:emit).never
    @package.emit_new_version_events([])
  end

  test 'emit_new_version_events does nothing when LiveEvent disabled' do
    LiveEvent.stubs(:enabled?).returns(false)
    LiveEvent.expects(:emit).never
    @package.emit_new_version_events([@version])
  end

  test 'emit_new_package_event swallows payload errors' do
    LiveEvent.stubs(:enabled?).returns(true)
    @package.stubs(:as_live_event_json).raises(NoMethodError, 'boom')

    assert_nothing_raised { @package.emit_new_package_event }
  end

  test 'emit_new_version_events swallows payload errors' do
    LiveEvent.stubs(:enabled?).returns(true)
    @version.stubs(:as_live_event_json).raises(NoMethodError, 'boom')

    assert_nothing_raised { @package.emit_new_version_events([@version]) }
  end

  test 'update_top_dependent_packages does nothing below threshold' do
    @package.update_column(:dependent_packages_count, TopDependentPackage::THRESHOLD)
    @package.update_top_dependent_packages
    assert_empty @package.top_dependent_packages
  end

  test 'update_top_dependent_packages clears stale rows below threshold' do
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [1, 2, 3], updated_at: Time.current)
    @package.update_column(:dependent_packages_count, 5)
    @package.update_top_dependent_packages
    assert_empty @package.top_dependent_packages.reload
  end

  test 'update_top_dependent_packages writes one row per sort above threshold' do
    deps = 3.times.map do |i|
      d = @registry.packages.create!(name: "dep#{i}", ecosystem: @registry.ecosystem,
                                      downloads: (i + 1) * 100,
                                      dependent_packages_count: 3 - i,
                                      dependent_repos_count: i,
                                      rankings: { 'average' => (i + 1).to_f })
      v = d.versions.create!(number: '1.0.0', latest: true)
      v.dependencies.create!(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')
      d
    end

    @package.update_column(:dependent_packages_count, TopDependentPackage::THRESHOLD + 1)
    @package.update_top_dependent_packages

    rows = @package.top_dependent_packages.reload.index_by(&:sort)
    assert_equal TopDependentPackage::SORTS.keys.sort, rows.keys.sort

    assert_equal [deps[2].id, deps[1].id, deps[0].id], rows['downloads'].dependent_ids
    assert_equal [deps[0].id, deps[1].id, deps[2].id], rows['dependent_packages_count'].dependent_ids
    assert_equal [deps[2].id, deps[1].id, deps[0].id], rows['dependent_repos_count'].dependent_ids
    assert_equal [deps[0].id, deps[1].id, deps[2].id], rows['rank'].dependent_ids
  end

  test 'update_top_dependent_packages upserts on repeat' do
    dep = @registry.packages.create!(name: 'dep', ecosystem: @registry.ecosystem, downloads: 100)
    v = dep.versions.create!(number: '1.0.0', latest: true)
    v.dependencies.create!(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    @package.update_column(:dependent_packages_count, TopDependentPackage::THRESHOLD + 1)
    @package.update_top_dependent_packages
    @package.update_top_dependent_packages

    assert_equal TopDependentPackage::SORTS.size, @package.top_dependent_packages.reload.count
  end

  test 'keywords includes active packages and excludes inactive ones' do
    @registry.packages.create!(name: 'active-gem', ecosystem: @registry.ecosystem, status: 'active', keywords: ['audit-keyword'])
    @registry.packages.create!(name: 'removed-gem', ecosystem: @registry.ecosystem, status: 'removed', keywords: ['removed-keyword'])

    keywords = Package.keywords.to_h { |keyword, count| [keyword, count.to_i] }

    assert_equal 1, keywords['audit-keyword']
    assert_nil keywords['removed-keyword']
  end

  test 'related_keywords tallies co-occurring keywords excluding the input' do
    @registry.packages.create!(name: 'a', ecosystem: @registry.ecosystem, keywords: %w[cli json fast])
    @registry.packages.create!(name: 'b', ecosystem: @registry.ecosystem, keywords: %w[cli json])
    @registry.packages.create!(name: 'c', ecosystem: @registry.ecosystem, keywords: %w[cli yaml])

    result = Package.related_keywords('cli')

    assert_equal [['json', 2], ['fast', 1], ['yaml', 1]].to_h, result.to_h
    refute_includes result.map(&:first), 'cli'
  end

  test 'related_keywords respects the relation it is called on' do
    other = Registry.create(name: 'other.example', url: 'https://other.example', ecosystem: @registry.ecosystem)
    @registry.packages.create!(name: 'a', ecosystem: @registry.ecosystem, keywords: %w[cli local])
    other.packages.create!(name: 'b', ecosystem: other.ecosystem, keywords: %w[cli elsewhere])

    result = @registry.packages.related_keywords('cli')

    assert_equal({ 'local' => 1 }, result.to_h)
  end

  test 'related_keywords plucks without joining preloaded associations' do
    @registry.packages.create!(name: 'a', ecosystem: @registry.ecosystem, keywords: %w[cli json])

    sql = Package.keyword('cli').limit(5000).select(:keywords).to_sql
    refute_match(/JOIN/i, sql)
  end

  test "update_rankings gives the sole package in a registry the top average" do
    registry = Registry.create!(name: "rank-sole.example", url: "https://rank-sole.example", ecosystem: "huggingface")
    package = registry.packages.create!(name: "org/model", ecosystem: "huggingface", downloads: 100)

    package.reload.update_rankings

    assert_equal 0, package.reload.rankings["average"]
  end

  test "update_rankings averages only fields that rank the package" do
    registry = Registry.create!(name: "rank-leader.example", url: "https://rank-leader.example", ecosystem: "huggingface")
    leader = registry.packages.create!(name: "org/leader", ecosystem: "huggingface", downloads: 100)
    other = registry.packages.create!(name: "org/other", ecosystem: "huggingface", downloads: 10)

    [leader, other].each { |package| package.reload.update_rankings }

    assert_equal 0, leader.reload.rankings["average"]
    assert_equal 50, other.reload.rankings["average"]
  end

  test "update_rankings gives the bottom average when every field ties at zero" do
    registry = Registry.create!(name: "rank-zero.example", url: "https://rank-zero.example", ecosystem: "huggingface")
    packages = 2.times.map { |i| registry.packages.create!(name: "org/zero-#{i}", ecosystem: "huggingface", downloads: 0) }

    packages.each { |package| package.reload.update_rankings }

    packages.each { |package| assert_equal 100, package.reload.rankings["average"] }
  end

  test 'destroy deletes versions and their dependencies and detaches dependents' do
    registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    package = registry.packages.create!(name: 'doomed', ecosystem: 'cargo')
    other = registry.packages.create!(name: 'survivor', ecosystem: 'cargo')
    doomed_versions = %w[1.0.0 2.0.0].map { |number| package.versions.create!(number: number) }
    doomed_versions.each { |version| version.dependencies.create!(ecosystem: 'cargo', package_name: 'survivor', package: other, requirements: '*') }
    other_version = other.versions.create!(number: '1.0.0')
    dependent = other_version.dependencies.create!(ecosystem: 'cargo', package_name: 'doomed', package: package, requirements: '*')
    unrelated = other_version.dependencies.create!(ecosystem: 'cargo', package_name: 'serde', requirements: '*')

    assert_difference -> { Version.count } => -2, -> { Dependency.count } => -2 do
      package.destroy!
    end

    assert_not Version.exists?(id: doomed_versions.map(&:id))
    assert_not Dependency.exists?(version_id: doomed_versions.map(&:id))
    assert_nil dependent.reload.package_id
    assert_equal 'doomed', dependent.package_name
    assert_equal other_version, dependent.version
    assert unrelated.reload
    assert_equal [other_version], other.versions.reload.to_a
  end

  context 'fetch_readme' do
    setup do
      registry = Registry.create!(name: 'carthage', url: 'https://github.com/Carthage/Carthage', ecosystem: 'carthage')
      @package = registry.packages.create!(name: 'readme-pkg', ecosystem: 'carthage',
                                           repo_metadata: { 'metadata' => { 'files' => { 'readme' => 'README.md' } } })
      @download_url = 'https://codeload.github.com/example/readme-pkg/tar.gz/refs/heads/master?token=a&b=c'
      @package.stubs(:download_url).returns(@download_url)
      @readme_api = 'https://archives.ecosyste.ms/api/v1/archives/readme'
    end

    should 'fetch the readme with the download url encoded as a query param' do
      readme = { 'plain' => 'Hello', 'name' => 'README.md' }
      request = stub_request(:get, @readme_api).with(query: { url: @download_url })
                                               .to_return(status: 200, body: readme.to_json, headers: { 'Content-Type' => 'application/json' })

      assert_equal readme, @package.fetch_readme
      assert_requested request
    end

    should 'return nil without a request when repo_metadata is blank' do
      @package.repo_metadata = nil

      assert_nil @package.fetch_readme
      assert_not_requested :get, /archives\.ecosyste\.ms/
    end

    should 'return nil without a request when metadata or files are missing' do
      [{ 'full_name' => 'example/readme-pkg' }, { 'metadata' => {} }, { 'metadata' => { 'files' => {} } },
       { 'metadata' => { 'files' => { 'readme' => '' } } }].each do |repo_metadata|
        @package.repo_metadata = repo_metadata

        assert_nil @package.fetch_readme
      end
      assert_not_requested :get, /archives\.ecosyste\.ms/
    end

    should 'return nil without a request when there is no download url' do
      @package.stubs(:download_url).returns(nil)

      assert_nil @package.fetch_readme
      assert_not_requested :get, /archives\.ecosyste\.ms/
    end

    should 'return nil when the archives request fails' do
      stub_request(:get, @readme_api).with(query: hash_including({})).to_return(status: 500)

      assert_nil @package.fetch_readme
    end
  end
end
