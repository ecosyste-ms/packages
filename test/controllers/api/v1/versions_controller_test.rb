require 'test_helper'

class ApiV1VersionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @package = @registry.packages.create(ecosystem: 'cargo', name: 'rand')
    @version = @package.versions.create(number: '1.0.0', metadata: {foo: 'bar'}, registry_id: @registry.id)

    @pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    @pypi_package = @pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )
    @pypi_version = @pypi_package.versions.create(number: '1.0.0', registry_id: @pypi_registry.id)
  end

  test "linked version reads prefer ordered repository tags and fall back for missing repositories" do
    previous = ENV["SHARED_VERSION_TAGS"]
    ENV["SHARED_VERSION_TAGS"] = "true"
    repo = Repository.create!(id: 5_000_000_000)
    first = { "name" => "v1.0.0", "sha" => "first" }
    repo.tags.create!(position: 0, metadata: first)
    repo.tags.create!(position: 1, metadata: { name: "1.0.0", sha: "second" })
    @package.update!(repo_metadata: { id: repo.id, tags: [{ name: "1.0.0", sha: "embedded" }] })
    assert_equal repo.id, @package.reload.repository_id
    get api_v1_registry_package_version_path(@registry, @package, @version)
    assert_response :success
    assert_equal first, response.parsed_body.fetch("related_tag")
    get latest_version_api_v1_registry_package_path(@registry, @package)
    assert_response :success
    assert_equal first, response.parsed_body.fetch("related_tag")

    @package.versions.create!(registry: @registry, number: "2.0.0")
    other = @registry.packages.create!(name: "other", ecosystem: "cargo", repo_metadata: {id: 7, tags: [{name: "v1"}]})
    other.versions.create!(registry: @registry, number: "1")
    assert_queries_match(/SELECT metadata FROM tags\b/, count: 1) do
      get versions_api_v1_registry_path(@registry)
      assert_response :success
    end
    recent = response.parsed_body.index_by { |v| v["number"] }
    assert_equal first, recent["1.0.0"]["related_tag"]
    assert_equal({ "name" => "v1" }, recent["1"]["related_tag"])
    get api_v1_registry_package_versions_path(@registry, @package)
    assert_response :success
    assert_equal({"1.0.0" => first, "2.0.0" => nil}, response.parsed_body.to_h { |v| [v["number"], v["related_tag"]] })

    ENV["SHARED_VERSION_TAGS"] = "false"
    get api_v1_registry_package_version_path(@registry, @package, @version)
    assert_equal "embedded", response.parsed_body.dig("related_tag", "sha")
    @package.update!(repo_metadata: {})
    assert_nil @package.reload.repository_id
  ensure
    ENV["SHARED_VERSION_TAGS"] = previous
  end


  test "metadata alone leaves embedded tags visible until a successful empty tag sync" do
    previous = ENV["SHARED_VERSION_TAGS"]
    ENV["SHARED_VERSION_TAGS"] = "true"
    @package.update!(repo_metadata: { id: 34, tags: [{ name: "v1.0.0" }] })
    Repository.sync_snapshot({"id" => 34}, nil, Time.current)
    get api_v1_registry_package_version_path(@registry, @package, @version)
    assert_response :success
    assert_equal "v1.0.0", response.parsed_body.dig("related_tag", "name")

    Repository.sync_snapshot({"id" => 34}, [], Time.current)
    get api_v1_registry_package_version_path(@registry, @package, @version)
    assert_response :success
    assert_nil response.parsed_body.fetch("related_tag")
  ensure
    ENV["SHARED_VERSION_TAGS"] = previous
  end

  test "shared tags support PyPI lookups through the normalized name in package metadata" do
    previous = ENV["SHARED_VERSION_TAGS"]
    ENV["SHARED_VERSION_TAGS"] = "true"
    repo = Repository.create!(id: 77)
    repo.tags.create!(position: 0, metadata: { name: "1.0.0" })
    @pypi_package.update!(name: "Tomli.W", repo_metadata: { id: 77 })
    get api_v1_registry_package_version_path(@pypi_registry, "tomli_w", @pypi_version)
    assert_response :success
    assert_equal "1.0.0", response.parsed_body.dig("related_tag", "name")
  ensure
    ENV["SHARED_VERSION_TAGS"] = previous
  end

  test 'normalized version lookups preserve package metadata and tags without fetching full package rows' do
    @pypi_package.update_columns(metadata: {documentation: 'https://example.org/docs', 'dist-tags' => {latest: '1.0.0'}},
                                 repo_metadata: {tags: [{name: 'v1.0.0', sha: 'abcdef'}]})
    @pypi_package.versions.create!(number: '2.0.0', registry: @pypi_registry)
    assert_no_queries_match(/SELECT "packages"\.\*/) do
      get api_v1_registry_package_versions_path(@pypi_registry, 'tomli_w')
      assert_response :success
      version = response.parsed_body.find { |item| item['number'] == '1.0.0' }
      assert_equal 'https://example.org/docs', version['documentation_url']
      assert_equal 'abcdef', version.dig('related_tag', 'sha')

      get api_v1_registry_package_version_path(@pypi_registry, 'tomli_w', @pypi_version)
      assert_response :success
      assert_equal 'abcdef', response.parsed_body.dig('related_tag', 'sha')

      get latest_version_api_v1_registry_package_path(@pypi_registry, 'tomli_w')
      assert_response :success
      assert_equal '1.0.0', response.parsed_body['number']

      get version_numbers_api_v1_registry_package_path(@pypi_registry, 'tomli_w')
      assert_response :success
      assert_equal %w[1.0.0 2.0.0], response.parsed_body.sort
    end
  end

  test 'version responses skip malformed repository tags and keep the first valid match' do
    first = { 'name' => 'v1.0.0', 'sha' => 'first' }
    tags = [nil, 'broken', {}, { name: 42 }, first, { name: '1.0.0', sha: 'second' }]
    @package.update_columns(repo_metadata: { tags: tags })

    get api_v1_registry_package_version_path(@registry, @package, @version)
    assert_response :success
    assert_equal first, response.parsed_body.fetch('related_tag')

    get api_v1_registry_package_versions_path(@registry, @package)
    assert_response :success
    assert_equal first, response.parsed_body.sole.fetch('related_tag')

    @package.versions.create!(registry: @registry, number: '2.0.0')
    get api_v1_registry_package_versions_path(@registry, @package)
    assert_response :success
    matches = response.parsed_body.to_h { |v| [v.fetch('number'), v.fetch('related_tag')] }
    assert_equal({ '1.0.0' => first, '2.0.0' => nil }, matches)
  end

  test 'version lists keep the first matching tag for each package' do
    first = { 'name' => 'v1.0.0', 'sha' => 'first' }
    @package.update_columns(repo_metadata: { tags: [first, { name: '1.0.0', sha: 'second' }, { name: '2.0.0' }] })
    @package.versions.create!(registry: @registry, number: 'v2.0.0')
    @package.versions.create!(registry: @registry, number: '3.0.0')
    other = @registry.packages.create!(ecosystem: 'cargo', name: 'serde', repo_metadata: { tags: [{ name: '1.0.0' }] })
    other.versions.create!(registry: @registry, number: '1.0.0')
    other.versions.create!(registry: @registry, number: '2.0.0')

    get api_v1_registry_package_versions_path(@registry, @package)
    assert_response :success
    tags = response.parsed_body.to_h { |v| [v.fetch('number'), v.fetch('related_tag')] }
    assert_equal({ '1.0.0' => first, 'v2.0.0' => { 'name' => '2.0.0' }, '3.0.0' => nil }, tags)

    get versions_api_v1_registry_path(@registry)
    assert_response :success
    packages = response.parsed_body.group_by { |v| v.fetch('package_url') }
    rand = packages.fetch(api_v1_registry_package_url(@registry, @package))
    serde = packages.fetch(api_v1_registry_package_url(@registry, other))
    assert_equal first, rand.find { |v| v['number'] == '1.0.0' }.fetch('related_tag')
    assert_equal({ 'name' => '1.0.0' }, serde.find { |v| v['number'] == '1.0.0' }.fetch('related_tag'))
    assert_nil serde.find { |v| v['number'] == '2.0.0' }.fetch('related_tag')
  end

  test 'version list links escape each version as a single route segment' do
    @version.update_columns(number: '1.0+foo/bar %?#é')
    get api_v1_registry_package_versions_path(@registry, @package)
    assert_response :success
    expected = api_v1_registry_package_version_url(@registry, @package, @version)
    assert_equal expected, response.parsed_body.sole.fetch('version_url')
    refute response.parsed_body.sole.key?('package_url')

    get versions_api_v1_registry_path(@registry)
    assert_response :success
    assert_equal expected, response.parsed_body.sole.fetch('version_url')
  end

  test 'list versions for a package' do
    get api_v1_registry_package_versions_path(registry_id: @registry.name, package_id: @package.name)
    assert_response :success
    assert_template 'versions/index', file: 'packages/versions.json.jbuilder'
    
    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'list versions includes normalized_licenses and license_expression' do
    @package.versions.create!(number: '2.0.0', licenses: 'MIT OR Apache-2.0', registry_id: @registry.id)

    get api_v1_registry_package_versions_path(registry_id: @registry.name, package_id: @package.name)
    assert_response :success

    versions = Oj.load(@response.body).index_by { |version| version['number'] }
    assert_equal ['MIT', 'Apache-2.0'], versions['2.0.0']['normalized_licenses']
    assert_equal 'MIT OR Apache-2.0', versions['2.0.0']['license_expression']
    assert versions['1.0.0'].key?('normalized_licenses')
    assert_nil versions['1.0.0']['normalized_licenses']
    assert_nil versions['1.0.0']['license_expression']
  end

  test 'get a version includes normalized_licenses and license_expression' do
    @version.update!(licenses: 'GPL-2.0-with-classpath-exception')

    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: @version.number)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal ['GPL-2.0-with-classpath-exception'], actual_response['normalized_licenses']
    assert_equal 'GPL-2.0-only WITH Classpath-exception-2.0', actual_response['license_expression']
  end

  test 'list versions distinguishes catalogue fallback from a matching publication timestamp' do
    timestamp = 1.year.ago.change(usec: 0)
    @package.versions.create!(number: '2.0.0', registry_id: @registry.id, published_at: timestamp, created_at: timestamp)
    @package.versions.create!(number: '3.0.0', registry_id: @registry.id, published_at: timestamp, created_at: timestamp + 1.day)

    get api_v1_registry_package_versions_path(registry_id: @registry.name, package_id: @package.name),
        params: { sort: 'created_at', order: 'asc', page: 1, per_page: 100 }
    assert_response :success

    versions = Oj.load(@response.body).index_by { |version| version.fetch('number') }
    undated = versions.fetch('1.0.0')
    assert_equal @version.created_at.as_json, undated.fetch('published_at')
    assert_nil undated.fetch('registry_published_at')
    assert_equal timestamp.as_json, versions.fetch('2.0.0').fetch('registry_published_at')
    assert_equal timestamp.as_json, versions.fetch('3.0.0').fetch('registry_published_at')
    assert_equal timestamp.as_json, versions.fetch('3.0.0').fetch('published_at')
  end

  test 'get a version exposes the stored publication date' do
    @version.update!(published_at: 2.years.ago)

    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: @version.number)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal @version.reload.published_at.as_json, actual_response['published_at']
    assert_equal @version.registry_published_at.as_json, actual_response['registry_published_at']
  end

  test 'get a version reports a null registry date when the registry supplied none' do
    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: @version.number)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal @version.published_at.as_json, actual_response['published_at']
    assert_nil actual_response.fetch('registry_published_at')
  end

  test 'list versions for a cocoapods package by encoded subspec name returns the root pod versions' do
    @cocoapods_registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org/', ecosystem: 'cocoapods', default: true)
    @cocoapods_package = @cocoapods_registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')
    @cocoapods_version = @cocoapods_package.versions.create(number: '1.17.6', registry_id: @cocoapods_registry.id)

    get '/api/v1/registries/cocoapods.org/packages/KSCrash%2FReporting%2FFilters/versions'
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.17.6', actual_response.first['number']
  end

  test 'get a version of a cocoapods package by encoded subspec name returns the root pod version' do
    @cocoapods_registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org/', ecosystem: 'cocoapods', default: true)
    @cocoapods_package = @cocoapods_registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')
    @cocoapods_version = @cocoapods_package.versions.create(number: '1.17.6', registry_id: @cocoapods_registry.id)

    get '/api/v1/registries/cocoapods.org/packages/KSCrash%2FReporting%2FFilters/versions/1.17.6'
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal @cocoapods_version.id, actual_response['id']
    assert_equal '1.17.6', actual_response['number']
    assert_equal 'pkg:cocoapods/KSCrash@1.17.6', actual_response['purl']
  end

  test 'list Conda versions with install commands' do
    registry = Registry.create!(name: 'anaconda.org', url: 'https://anaconda.org', ecosystem: 'conda', metadata: { kind: 'conda-forge' })
    package = registry.packages.create!(name: 'llama.cpp', ecosystem: 'conda')
    package.versions.create!(number: '1.0.0', registry: registry)

    get api_v1_registry_package_versions_path(registry_id: registry.name, package_id: package.name)

    assert_response :success
    assert_equal 'conda install -c conda-forge llama.cpp=1.0.0', response.parsed_body.sole['install_command']
  end

  test 'list recent SwiftPM versions with documentation links' do
    registry = Registry.create!(name: 'swiftpackageindex.com', url: 'https://swiftpackageindex.com', ecosystem: 'swiftpm')
    package = registry.packages.create!(name: 'github.com/vishalkevin11/TTDateFormatter', ecosystem: 'swiftpm')
    package.versions.create!(number: '1.0.0', registry: registry)

    get versions_api_v1_registry_path(id: registry.name)

    assert_response :success
    assert_equal 'https://swiftpackageindex.com/vishalkevin11/TTDateFormatter/1.0.0/documentation', response.parsed_body.sole['documentation_url']
  end

  test 'list OpenBSD versions without downloading registry metadata' do
    registry = Registry.create!(
      default: true,
      name: 'openbsd-7.9-amd64',
      url: 'https://cdn.openbsd.org/pub/OpenBSD/7.9/packages/amd64',
      ecosystem: 'openbsd',
      metadata: { 'arch' => 'amd64', 'sqlports_tgz' => 'sqlports-7.54.tgz' }
    )
    package = registry.packages.create!(
      ecosystem: 'openbsd',
      name: 'devel/protobuf-c',
      metadata: { 'fullpkgname' => 'protobuf-c-1.5.2' }
    )
    package.versions.create!(
      number: '1.5.2',
      metadata: { 'fullpkgname' => 'protobuf-c-1.5.2' },
      registry_id: registry.id
    )
    Ecosystem::Openbsd.any_instance.expects(:download_and_cache).never

    get api_v1_registry_package_versions_path(registry_id: registry.name, package_id: package.name)

    assert_response :success
    version = response.parsed_body.first
    assert_equal 'https://cdn.openbsd.org/pub/OpenBSD/7.9/packages/amd64/protobuf-c-1.5.2.tgz', version['download_url']
    assert_equal 'pkg_add protobuf-c-1.5.2', version['install_command']
  end

  test 'list FreeBSD versions without downloading registry metadata' do
    registry = Registry.create!(
      default: true,
      name: 'freebsd-14-amd64-latest',
      url: 'https://pkg.freebsd.org/FreeBSD:14:amd64/latest',
      ecosystem: 'freebsd'
    )
    package = registry.packages.create!(
      ecosystem: 'freebsd',
      name: 'zsh-you-should-use',
      metadata: { 'origin' => 'shells/zsh-you-should-use', 'abi' => 'FreeBSD:14:amd64' }
    )
    package.versions.create!(
      number: '1.10.0',
      metadata: { 'repopath' => 'All/Hashed/zsh.pkg' },
      registry_id: registry.id
    )
    Ecosystem::Freebsd.any_instance.expects(:download_and_cache).never

    get api_v1_registry_package_versions_path(registry_id: registry.name, package_id: package.name)

    assert_response :success
    version = response.parsed_body.first
    assert_equal 'https://pkg.freebsd.org/FreeBSD:14:amd64/latest/All/Hashed/zsh.pkg', version['download_url']
    assert_equal 'pkg install zsh-you-should-use', version['install_command']
  end

  test 'list pkgsrc versions without downloading registry metadata' do
    registry = Registry.create!(
      default: true,
      name: 'pkgsrc-test',
      url: 'https://cdn.example.test/pkgs/All',
      ecosystem: 'pkgsrc'
    )
    package = registry.packages.create!(
      ecosystem: 'pkgsrc',
      name: 'games/hello-kitty',
      metadata: { 'pkgbase' => 'hello-kitty' }
    )
    package.versions.create!(
      number: '2.6',
      metadata: {
        'file_name' => 'hello-kitty-2.6.tgz',
        'pkgname' => 'hello-kitty-2.6'
      },
      registry_id: registry.id
    )
    Ecosystem::Pkgsrc.any_instance.expects(:download_and_cache).never

    get api_v1_registry_package_versions_path(registry_id: registry.name, package_id: package.name)

    assert_response :success
    version = response.parsed_body.first
    assert_equal 'https://cdn.example.test/pkgs/All/hello-kitty-2.6.tgz', version['download_url']
    assert_equal 'pkg_add hello-kitty-2.6', version['install_command']
  end

  test 'get version of a package' do
    @version.update!(metadata: { foo: 'bar', immutable: false })
    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success
    assert_template 'versions/show', file: 'versions/show.json.jbuilder'
    
    actual_response = Oj.load(@response.body)

    assert_equal actual_response['number'], "1.0.0"
    assert_equal actual_response['immutable'], false
    assert_equal actual_response['metadata'], {"foo"=>"bar", "immutable"=>false}
  end

  test 'version responses include only advisories affecting that version' do
    @package.update!(advisories: [
      {
        "uuid" => "GHSA-affected",
        "identifiers" => ["GHSA-affected"],
        "packages" => [
          {
            "ecosystem" => "cargo",
            "package_name" => "rand",
            "versions" => [
              { "vulnerable_version_range" => ">= 1.0.0, < 2.0.0", "first_patched_version" => "2.0.0" }
            ]
          }
        ]
      },
      {
        "uuid" => "GHSA-fixed",
        "identifiers" => ["GHSA-fixed"],
        "packages" => [
          {
            "ecosystem" => "cargo",
            "package_name" => "rand",
            "versions" => [{ "vulnerable_version_range" => ">= 2.0.0" }]
          }
        ]
      }
    ])

    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: @version.number)
    assert_response :success
    assert_equal ["GHSA-affected"], Oj.load(@response.body)["advisories"].pluck("uuid")

    get api_v1_registry_package_versions_path(registry_id: @registry.name, package_id: @package.name)
    assert_response :success
    assert_equal ["GHSA-affected"], Oj.load(@response.body).first["advisories"].pluck("uuid")

    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_equal ["GHSA-affected"], Oj.load(@response.body)["advisories"].pluck("uuid")

    get versions_api_v1_registry_path(id: @registry.name)
    assert_response :success
    assert_equal ["GHSA-affected"], Oj.load(@response.body).first["advisories"].pluck("uuid")

    @version.update_column(:integrity, "sha256-#{'a' * 64}")
    get lookup_api_v1_versions_path(integrity: "sha256-#{'a' * 64}")
    assert_response :success
    assert_equal ["GHSA-affected"], Oj.load(@response.body).first["advisories"].pluck("uuid")
  end

  test 'version response cache validators include advisory updates' do
    get api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: @version.number)
    assert_response :success
    etag = @response.headers["ETag"]

    get api_v1_registry_package_version_path(
      registry_id: @registry.name,
      package_id: @package.name,
      id: @version.number
    ), headers: { "If-None-Match" => etag }
    assert_response :not_modified

    @package.update!(advisories: [{ "uuid" => "GHSA-cache", "identifiers" => [], "packages" => [] }])

    get api_v1_registry_package_version_path(
      registry_id: @registry.name,
      package_id: @package.name,
      id: @version.number
    ), headers: { "If-None-Match" => etag }
    assert_response :success
  end

  test 'get recent versions' do
    get versions_api_v1_registry_path(id: @registry.name)
    assert_response :success
    assert_template 'versions/recent', file: 'versions/recent.json.jbuilder'

    actual_response = Oj.load(@response.body)

    first_version = actual_response.first

    assert_equal first_version['package_url'], api_v1_registry_package_url(registry_id: @registry.name, id: @package.name)
    assert_equal first_version['number'], "1.0.0"
    assert_equal first_version['metadata'], {"foo"=>"bar"}
    assert_nil first_version.fetch('registry_published_at')
  end

  test 'recent versions preload packages without issue metadata and retain advisories' do
    @package.update_columns(issue_metadata: { 'past_year_committers_count' => 12 }, advisories: [{
      'uuid' => 'cargo-advisory',
      'packages' => [{ 'ecosystem' => 'cargo', 'package_name' => @package.name,
        'versions' => [{ 'vulnerable_version_range' => '< 2.0.0' }] }]
    }])

    get versions_api_v1_registry_path(@registry)
    assert_response :success
    assert_equal ['cargo-advisory'], response.parsed_body.sole.fetch('advisories').pluck('uuid')
    package = assigns(:versions).sole.package
    refute package.has_attribute?(:issue_metadata)
    assert package.association(:registry).loaded?
  end

  test 'recent versions load only matching tags per package and preserve the first match' do
    first = { 'name' => 'v1.0.0', 'commit' => { 'sha' => 'abc123' } }
    second = { 'name' => '2.0.0', 'html_url' => 'https://example.org/tag/2' }
    @package.update_columns(repo_metadata: { 'tags' => [first, { 'name' => '1.0.0' }, second, { 'name' => '3.0.0' }] })
    @package.versions.create!(number: 'v2.0.0', registry: @registry)
    other = @registry.packages.create!(name: 'other', ecosystem: 'cargo', repo_metadata: { 'tags' => [first] })
    other.versions.create!(number: '3.0.0', registry: @registry)

    get versions_api_v1_registry_path(@registry)
    assert_response :success
    tags = response.parsed_body.to_h { |row| [row.fetch('number'), row.fetch('related_tag')] }
    assert_equal({ '1.0.0' => first, 'v2.0.0' => second, '3.0.0' => nil }, tags)
    packages = assigns(:versions).map(&:package).index_by(&:id)
    refute packages.fetch(@package.id).has_attribute?(:repo_metadata)
    assert_equal %w[v1.0.0 1.0.0 2.0.0], packages.fetch(@package.id).recent_tags.pluck('name')
    assert_empty Array(packages.fetch(other.id).recent_tags)
  end

  test 'recent versions ignore missing or non-array repository tags' do
    [nil, {}, { tags: 'broken' }, { tags: { name: '1.0.0' } }].each do |metadata|
      @package.update_columns(repo_metadata: metadata)
      get versions_api_v1_registry_path(@registry)
      assert_response :success
      assert_nil response.parsed_body.sole.fetch('related_tag')
    end
  end

  test 'recent versions skip malformed tags and strip only one v prefix' do
    @version.update_columns(number: 'vv1.0')
    tag = { 'name' => 'vv1.0', 'sha' => 'abc123' }
    @package.update_columns(repo_metadata: { tags: [nil, 'broken', {}, { name: 42 }, { name: 'v1.0' }, tag] })

    get versions_api_v1_registry_path(@registry)
    assert_response :success
    assert_equal tag, response.parsed_body.sole.fetch('related_tag')
  end

  test 'get recent versions excludes versions with invalid package_id' do
    dangling_version = @registry.versions.new(number: '2.0.0', package_id: 999_999, registry_id: @registry.id)
    dangling_version.save(validate: false)
  
    get versions_api_v1_registry_path(id: @registry.name)
    assert_response :success
    actual_response = Oj.load(@response.body)
  
    assert_equal 1, actual_response.length
    first_version = actual_response.first
    assert_equal first_version['number'], '1.0.0'
    assert_equal first_version['metadata'], { 'foo' => 'bar' }
  end

  test 'lookup version by full integrity' do
    @version.update_column(:integrity, "sha256-#{'a' * 64}")

    get lookup_api_v1_versions_path(integrity: "sha256-#{'a' * 64}")
    assert_response :success
    assert_template 'versions/lookup', file: 'versions/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
    assert_equal @package.name, actual_response.first['package']['name']
    assert actual_response.first['package']['registry'].key?('versions_count')
    assert actual_response.first['package']['registry'].key?('downloads')
    assert actual_response.first['package']['registry'].key?('purl_type')
  end

  test 'lookup version by full integrity with uppercase algorithm prefix' do
    @version.update_column(:integrity, "sha256-#{'a' * 64}")

    get lookup_api_v1_versions_path(integrity: "SHA256-#{'A' * 64}")
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version by full integrity with base64 digest' do
    digest = '47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU='
    @version.update_column(:integrity, "sha256-#{digest}")

    get lookup_api_v1_versions_path(integrity: "SHA256-#{digest}")
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version by sha256 hex parameter' do
    hex = 'b' * 64
    @version.update_column(:integrity, "sha256-#{hex}")

    get lookup_api_v1_versions_path(sha256: hex.upcase)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version by sha1 hex parameter' do
    hex = 'c' * 40
    @version.update_column(:integrity, "sha1-#{hex}")

    get lookup_api_v1_versions_path(sha1: hex.upcase)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version by sha512 hex parameter' do
    hex = 'd' * 128
    @version.update_column(:integrity, "sha512-#{hex}")

    get lookup_api_v1_versions_path(sha512: hex.upcase)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version by bare integrity hex' do
    hex = 'e' * 64
    @version.update_column(:integrity, "sha256-#{hex}")

    get lookup_api_v1_versions_path(integrity: hex.upcase)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal '1.0.0', actual_response.first['number']
  end

  test 'lookup version returns bad request without integrity parameter' do
    get lookup_api_v1_versions_path
    assert_response :bad_request

    actual_response = Oj.load(@response.body)

    assert_equal 'Missing integrity parameter', actual_response['error']
  end

  test 'lookup version returns empty array without match' do
    @version.update_column(:integrity, "sha256-#{'f' * 64}")

    get lookup_api_v1_versions_path(sha256: '0' * 64)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal [], actual_response
  end

  test 'get version numbers' do
    get version_numbers_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal actual_response, ["1.0.0"]
  end

  test 'get codemeta for a version' do
    get codemeta_api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success
    assert_template 'versions/codemeta', file: 'versions/codemeta.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response['@context'], 'https://w3id.org/codemeta/3.0'
    assert_equal actual_response['@type'], 'SoftwareSourceCode'
    assert_equal actual_response['identifier'], @version.purl
    assert_equal actual_response['name'], @package.name
    assert_equal actual_response['version'], '1.0.0'
    assert_equal actual_response['softwareVersion'], '1.0.0'
    assert_equal actual_response['applicationCategory'], @package.ecosystem
  end

  test 'get codemeta for version with full metadata' do
    maintainer = Maintainer.create(
      login: 'test-maintainer',
      uuid: SecureRandom.uuid,
      url: 'https://github.com/test-maintainer',
      registry: @registry
    )

    @package.update(
      description: 'A random number generator',
      repository_url: 'https://github.com/rust-random/rand',
      homepage: 'https://rust-random.github.io/rand',
      keywords_array: ['random', 'rng'],
      language: 'Rust',
      normalized_licenses: ['MIT', 'Apache-2.0'],
      repo_metadata: {
        'html_url' => 'https://github.com/rust-random/rand',
        'default_branch' => 'master',
        'stargazers_count' => 500,
        'forks_count' => 75,
        'metadata' => {
          'funding' => {
            'github' => ['rust-random']
          }
        }
      }
    )

    @package.maintainerships.create(maintainer: maintainer)

    @version.update(
      published_at: 1.year.ago,
      licenses: 'MIT'
    )

    get codemeta_api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal actual_response['@context'], 'https://w3id.org/codemeta/3.0'
    assert_equal actual_response['@type'], 'SoftwareSourceCode'
    assert_equal actual_response['name'], 'rand'
    assert_equal actual_response['description'], 'A random number generator'
    assert_equal actual_response['version'], '1.0.0'
    assert_equal actual_response['softwareVersion'], '1.0.0'
    assert_equal actual_response['license'], 'https://spdx.org/licenses/MIT'
    assert_equal actual_response['codeRepository'], 'https://github.com/rust-random/rand'
    assert_equal actual_response['issueTracker'], 'https://github.com/rust-random/rand/issues'
    assert_equal actual_response['url'], 'https://rust-random.github.io/rand'
    assert_equal actual_response['keywords'], ['random', 'rng']
    assert_equal actual_response['programmingLanguage']['@type'], 'ComputerLanguage'
    assert_equal actual_response['programmingLanguage']['name'], 'Rust'
    assert_equal actual_response['maintainer'].length, 1
    assert_equal actual_response['maintainer'].first['@type'], 'Person'
    assert_equal actual_response['maintainer'].first['name'], 'test-maintainer'
    assert_equal actual_response['maintainer'].first['url'], 'https://github.com/test-maintainer'
    assert_equal actual_response['author'].length, 1
    assert_equal actual_response['copyrightHolder'].length, 1
    assert_equal actual_response['copyrightYear'], 1.year.ago.year
    assert_equal actual_response['applicationCategory'], 'cargo'
    assert_equal actual_response['runtimePlatform'], 'cargo'
    assert_equal actual_response['developmentStatus'], 'active'
    assert_equal actual_response['funder'].length, 1
    assert_equal actual_response['funder'].first['url'], 'https://github.com/sponsors/rust-random'
    assert_equal actual_response['https://www.w3.org/ns/activitystreams#likes'], 500
    assert_equal actual_response['https://forgefed.org/ns#forks'], 75
  end

  test 'get codemeta for a version with a comma separated license list' do
    @version.update(licenses: 'MIT,BSD-3-Clause')

    get codemeta_api_v1_registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['license'], ['https://spdx.org/licenses/MIT', 'https://spdx.org/licenses/BSD-3-Clause']
  end

  test 'get version numbers for pypi package with underscore in name' do
    get version_numbers_api_v1_registry_package_path(registry_id: @pypi_registry.name, id: 'tomli_w')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response, ['1.0.0']
  end

  test 'get version numbers for pypi package with hyphen in name' do
    get version_numbers_api_v1_registry_package_path(registry_id: @pypi_registry.name, id: 'tomli-w')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response, ['1.0.0']
  end

  test 'list versions for pypi package with underscore in name' do
    get api_v1_registry_package_versions_path(registry_id: @pypi_registry.name, package_id: 'tomli_w')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response.length, 1
    assert_equal actual_response.first['number'], '1.0.0'
  end

  test 'get version of pypi package with underscore in name' do
    get api_v1_registry_package_version_path(registry_id: @pypi_registry.name, package_id: 'tomli_w', id: '1.0.0')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['number'], '1.0.0'
  end

  test 'get codemeta for pypi package with underscore in name' do
    get codemeta_api_v1_registry_package_version_path(registry_id: @pypi_registry.name, package_id: 'tomli_w', id: '1.0.0')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['name'], 'tomli-w'
    assert_equal actual_response['version'], '1.0.0'
  end
end
