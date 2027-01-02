require 'test_helper'

class ApiV1PackagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @package = @registry.packages.create(ecosystem: 'cargo', name: 'rand', metadata: {foo: 'bar'})
  end

  test 'an unchanged npm sync refreshes the package response validator' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'base62', ecosystem: 'npm', last_synced_at: 2.days.ago)
    url = 'https://registry.npmjs.org/base62'
    stub_request(:get, url).to_return(body: file_fixture('npm/base62'), headers: { 'ETag' => '"one"' })
    conditional = stub_request(:get, url).with(headers: { 'If-None-Match' => '"one"' }).to_return(status: 304)
    SyncPackageByIdWorker.new.perform(registry.id, package.id)
    path = api_v1_registry_package_path(registry, package)
    get path
    assert_response :ok
    etag = response.headers.fetch('ETag')

    travel 2.days do
      SyncPackageByIdWorker.new.perform(registry.id, package.id)
      assert_requested conditional
      get path, headers: { 'If-None-Match' => etag }
      assert_response :ok
      assert_equal Time.current, Time.iso8601(response.parsed_body.fetch('last_synced_at'))
    end
  end

  test 'status check time stays internal on full and compact package responses' do
    @package.update!(last_synced_at: 1.day.ago, last_status_checked_at: Time.current)
    [false, true].each do |compact|
      get api_v1_registry_package_path(@registry, @package), params: { compact: compact }
      assert_response :success
      refute response.parsed_body.key?('last_status_checked_at')
      assert_equal @package.last_synced_at.as_json, response.parsed_body.fetch('last_synced_at') unless compact
    end
  end

  test 'registry lists preserve distinct snapshots of the same size and repository' do
    tags = 500.times.map { |i| {'name' => "v#{i}", 'sha' => i.to_s.rjust(40, '0')} }
    snapshot = {'id' => 123, 'tags' => tags, 'license' => 'MIT'}
    @package.update!(repo_metadata: snapshot)
    @registry.packages.create!(name: 'rand_core', ecosystem: 'cargo', repo_metadata: snapshot)
    other = snapshot.merge('tags' => tags.reverse, 'license' => 'ISC')
    @registry.packages.create!(name: 'rand_chacha', ecosystem: 'cargo', repo_metadata: other)

    get api_v1_registry_packages_path(@registry), params: {clickhouse: false}
    assert_response :success
    rows = response.parsed_body.index_by { |row| row.fetch('name') }
    assert_equal snapshot, rows.fetch('rand').fetch('repo_metadata')
    assert_equal snapshot, rows.fetch('rand_core').fetch('repo_metadata')
    assert_equal other, rows.fetch('rand_chacha').fetch('repo_metadata')
    assert_equal 'MIT', rows.fetch('rand_core').fetch('licenses')
    assert_equal 'ISC', rows.fetch('rand_chacha').fetch('licenses')
  end

  test 'compact package details return one normalized package with a separate ETag' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'tomli-w', ecosystem: 'pypi', repo_metadata: {id: 12, license: 'MIT'})
    path = api_v1_registry_package_path(registry, 'tomli_w')
    get path
    assert_response :success
    assert response.parsed_body.key?('maintainers')
    etag = response.headers.fetch('ETag')

    assert_no_queries_match(/FROM "(maintainerships|maintainers|tags)"/) do
      get path, params: {compact: true}, headers: {'If-None-Match' => etag}
    end
    assert_response :success
    compact = response.parsed_body
    assert_equal package.id, compact.fetch('id')
    assert_equal 'MIT', compact.fetch('licenses')
    refute compact.key?('maintainers')
    compact_etag = response.headers.fetch('ETag')
    get path, params: {compact: true}, headers: {'If-None-Match' => compact_etag}
    assert_response :not_modified
    get path, headers: {'If-None-Match' => compact_etag}
    assert_response :success
    get api_v1_registry_package_path(registry, 'missing'), params: {compact: true}
    assert_response :not_found
  end

  test 'compact lookup invalidates its ETag when only the compact template changes' do
    ActionView::Digestor.stubs(:digest).returns('unchanged')
    ActionView::Digestor.stubs(:digest).with { |opts| opts[:name] == 'api/v1/packages/compact' }.returns('original', 'changed')
    path = lookup_api_v1_packages_path(name: @package.name, compact: true)
    get path
    assert_response :success
    etag = response.headers.fetch('ETag')

    get path, headers: {'If-None-Match' => etag}
    assert_response :success
    refute_equal etag, response.headers.fetch('ETag')
  end

  test 'compact lookup preserves identifiers and fallback licenses without the full documents' do
    @package.update!(repository_url: 'https://github.com/rust-random/rand', licenses: "\t",
      repo_metadata: {id: 123, fork: false, license: 'MIT', tags: [{name: 'v1'}]})
    path = lookup_api_v1_packages_path(repository_url: @package.repository_url)
    get path
    full = response.parsed_body.first
    etag = response.headers['ETag']
    assert_equal 'v1', full.dig('repo_metadata', 'tags', 0, 'name')

    assert_no_queries_match(/FROM "(maintainerships|maintainers)"/) do
      get path, params: {compact: true}, headers: {'If-None-Match' => etag}
    end
    assert_response :success
    compact = response.parsed_body.first
    assert_equal full.slice(*compact.keys.excluding('registry', 'repo_metadata', 'package_url')),
      compact.except('registry', 'repo_metadata', 'package_url')
    assert_equal 'MIT', compact.fetch('licenses')
    assert_equal({'name' => @registry.name}, compact.fetch('registry'))
    assert_equal({'id' => 123, 'fork' => false}, compact.fetch('repo_metadata'))
    assert_equal api_v1_registry_package_url(@registry, @package), compact.fetch('package_url')
    assert_empty compact.keys & %w[metadata issue_metadata advisories maintainers]
    compact_etag = response.headers['ETag']
    get path, params: {compact: true}, headers: {'If-None-Match' => compact_etag}
    assert_response :not_modified
    get path, params: {compact: false}, headers: {'If-None-Match' => compact_etag}
    assert_response :success
    assert_equal full, response.parsed_body.first
  end

  test 'compact registry lookup and lists keep architecture qualifiers and missing repository fields' do
    registry = Registry.create!(name: 'alpine.example', url: 'https://alpine.example', ecosystem: 'alpine')
    package = registry.packages.create!(name: 'curl', ecosystem: 'alpine', metadata: {architecture: 'aarch64'}, repo_metadata: nil)
    assert_includes package.purl, 'arch=aarch64'
    [lookup_api_v1_registry_path(id: registry.name, name: package.name), api_v1_registry_packages_path(registry)].each do |path|
      get path, params: {compact: true}
      assert_response :success
      result = response.parsed_body.first
      assert_equal package.purl, result.fetch('purl')
      assert_equal({'id' => nil, 'fork' => nil}, result.fetch('repo_metadata'))
      refute result.key?('metadata')
    end
  end

  test 'compact Julia detail and list responses preserve the UUID qualifier' do
    registry = Registry.create!(name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia', default: true)
    package = registry.packages.create!(name: 'Dates', ecosystem: 'julia', metadata: {uuid: 'ade2ca70-3891-5945-98fb-dc099432e06a'})

    get api_v1_registry_package_path(registry, package.name), params: {compact: true}
    assert_response :success
    assert_equal package.purl, response.parsed_body.fetch('purl')
    refute response.parsed_body.key?('metadata')

    get api_v1_registry_packages_path(registry), params: {compact: true, clickhouse: false}
    assert_response :success
    assert_equal [package.purl], response.parsed_body.pluck('purl')
  end

  test 'compact Arch listings preserve the architecture and upstream PURL qualifiers' do
    registry = Registry.create!(name: 'archlinux.org', url: 'https://archlinux.org', ecosystem: 'arch', default: true)
    registry.packages.create!(name: 'jq', ecosystem: 'arch', metadata: {arch: 'x86_64', pkgbase: 'jq'})

    get api_v1_registry_packages_path(registry), params: {compact: true, clickhouse: false}
    assert_response :success
    assert_equal 'pkg:alpm/arch/jq?arch=x86_64&upstream=jq', response.parsed_body.first.fetch('purl')
  end

  test 'compact related and dependent lists include IDs for graph traversal' do
    @package.update!(repository_url: 'https://github.com/rust-random/rand')
    dependent = @registry.packages.create!(name: 'rand-core', ecosystem: 'cargo', repository_url: @package.repository_url)
    version = dependent.versions.create!(number: '1.0', latest: true)
    version.dependencies.create!(package: @package, package_name: @package.name, ecosystem: 'cargo', requirements: '*', kind: 'runtime')
    [related_packages_api_v1_registry_package_path(@registry, @package),
     dependent_packages_api_v1_registry_package_path(@registry, @package)].each do |path|
      get path, params: {compact: true, clickhouse: false}
      assert_response :success
      assert_equal [dependent.id], response.parsed_body.pluck('id')
      refute response.parsed_body.first.key?('metadata')
    end
  end

  test 'bulk lookup keeps registry metadata and links separate across registries' do
    mirror = Registry.create!(name: 'cargo mirror', url: 'https://mirror.example.org', ecosystem: 'cargo', metadata: { 'mirror' => true })
    mirror.packages.create!(ecosystem: 'cargo', name: 'example')
    @registry.packages.create!(ecosystem: 'cargo', name: 'serde')

    post bulk_lookup_api_v1_packages_path, params: { names: %w[rand serde example] }
    assert_response :success
    registries = response.parsed_body.to_h { |p| [p.fetch('name'), p.fetch('registry')] }
    assert_equal registries.fetch('rand'), registries.fetch('serde')
    assert_equal api_v1_registry_packages_url(@registry), registries.fetch('rand').fetch('packages_url')
    assert_equal api_v1_registry_packages_url(mirror), registries.fetch('example').fetch('packages_url')
    assert_equal mirror.metadata, registries.fetch('example').fetch('metadata')
  end

  test 'large package JSON fields retain escaping and reflect subsequent updates' do
    path = api_v1_registry_package_path(@registry, @package)
    text = "example <>&\u2028\u2029" * 2000
    issues = { 'maintainers' => [{ 'login' => text }] }
    advisories = [{ 'description' => text, 'withdrawn_at' => nil }]
    @package.update_columns(issue_metadata: issues, advisories: advisories)
    get path
    assert_response :success
    assert_includes response.body, %("issue_metadata":#{issues.to_json})
    assert_includes response.body, %("advisories":#{advisories.to_json})

    @package.update_columns(issue_metadata: nil, advisories: [])
    get path
    assert_nil response.parsed_body.fetch('issue_metadata')
    assert_equal [], response.parsed_body.fetch('advisories')
  end

  test 'package links and maintainer fields match the nested routes' do
    @package.update_columns(name: '@scope/a.b+c %?#')
    maintainer = @registry.maintainers.create!(login: 'a+b', uuid: 'user-1')
    membership = @package.maintainerships.create!(maintainer: maintainer, role: 'author')

    get api_v1_registry_packages_path(registry_id: @registry.name)
    assert_response :success
    package = response.parsed_body.first
    assert_equal api_v1_registry_package_versions_url(@registry, @package), package['versions_url']
    assert_equal version_numbers_api_v1_registry_package_url(@registry, @package), package['version_numbers_url']
    assert_equal latest_version_api_v1_registry_package_url(@registry, @package), package['latest_version_url']
    assert_equal dependent_packages_api_v1_registry_package_url(@registry, @package), package['dependent_packages_url']
    assert_equal related_packages_api_v1_registry_package_url(@registry, @package), package['related_packages_url']
    assert_equal codemeta_api_v1_registry_package_url(@registry, @package), package['codemeta_url']
    author = package.fetch('maintainers').sole
    assert_equal maintainer.uuid, author['uuid']
    assert_equal membership.role, author['role']
    assert_equal membership.created_at.as_json, author['created_at']
    assert_equal packages_api_v1_registry_maintainer_url(@registry, maintainer), author['packages_url']
  end

  test 'list packages for a registry' do
    get api_v1_registry_packages_path(registry_id: @registry.name)
    assert_response :success
    assert_template 'packages/index', file: 'packages/index.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'reject pagination beyond the page cap' do
    get api_v1_registry_packages_path(registry_id: @registry.name, page: Api::V1::ApplicationController::MAX_PAGE + 1)
    assert_response :bad_request
    assert_includes Oj.load(@response.body)['error'], 'open-data'
  end

  test 'allow pagination at the page cap' do
    get api_v1_registry_packages_path(registry_id: @registry.name, page: Api::V1::ApplicationController::MAX_PAGE)
    assert_response :success
  end

  test 'serialise timestamps with microsecond precision for cursor pagination' do
    @package.update_columns(updated_at: Time.utc(2026, 11, 1, 0, 7, 11, 830456))
    get api_v1_registry_packages_path(registry_id: @registry.name)
    assert_response :success
    assert_equal '2026-11-01T00:07:11.830456Z', Oj.load(@response.body).first['updated_at']
  end

  test 'list critical packages for a registry' do
    @critical_package = @registry.packages.create(ecosystem: 'cargo', name: 'semver', critical: true)
    get api_v1_registry_packages_path(registry_id: @registry.name, critical: true)
    assert_response :success
    assert_template 'packages/index', file: 'packages/index.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'list package names for a registry' do
    get package_names_api_v1_registry_path(id: @registry.name)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first, @package.name
  end

  test 'list package names with prefix filter' do
    @registry.packages.create(ecosystem: 'cargo', name: 'random-utils')
    @registry.packages.create(ecosystem: 'cargo', name: 'other-package')

    get package_names_api_v1_registry_path(id: @registry.name, prefix: 'ran')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 2, actual_response.length
    assert_includes actual_response, 'rand'
    assert_includes actual_response, 'random-utils'
    refute_includes actual_response, 'other-package'
  end

  test 'list package names with prefix filter case insensitive' do
    @registry.packages.create(ecosystem: 'cargo', name: 'Random-Utils')

    get package_names_api_v1_registry_path(id: @registry.name, prefix: 'RAN')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 2, actual_response.length
    assert_includes actual_response, 'rand'
    assert_includes actual_response, 'Random-Utils'
  end

  test 'list package names with postfix filter' do
    @registry.packages.create(ecosystem: 'cargo', name: 'my-rand')
    @registry.packages.create(ecosystem: 'cargo', name: 'other-package')

    get package_names_api_v1_registry_path(id: @registry.name, postfix: 'rand')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 2, actual_response.length
    assert_includes actual_response, 'rand'
    assert_includes actual_response, 'my-rand'
    refute_includes actual_response, 'other-package'
  end

  test 'list package names with postfix filter case insensitive' do
    @registry.packages.create(ecosystem: 'cargo', name: 'my-RAND')

    get package_names_api_v1_registry_path(id: @registry.name, postfix: 'Rand')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 2, actual_response.length
    assert_includes actual_response, 'rand'
    assert_includes actual_response, 'my-RAND'
  end

  test 'list package names with both prefix and postfix filters' do
    @registry.packages.create(ecosystem: 'cargo', name: 'rand-core')
    @registry.packages.create(ecosystem: 'cargo', name: 'my-rand-core')
    @registry.packages.create(ecosystem: 'cargo', name: 'rand-utils')

    get package_names_api_v1_registry_path(id: @registry.name, prefix: 'rand', postfix: 'core')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_includes actual_response, 'rand-core'
  end

  test 'get a package for a registry' do
    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_template 'packages/show', file: 'packages/show.json.jbuilder'
    
    actual_response = Oj.load(@response.body)

    assert_equal actual_response["name"], @package.name
    assert_equal actual_response['metadata'], {"foo"=>"bar"}
  end

  test 'get a package includes license_expression' do
    @package.update!(licenses: '(Apache-2.0 OR BSD-3-Clause) AND PSF-2.0')

    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal '(Apache-2.0 OR BSD-3-Clause) AND PSF-2.0', actual_response['license_expression']
  end

  test 'get a cocoapods package by encoded subspec name returns the root pod' do
    @registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org/', ecosystem: 'cocoapods', default: true)
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get '/api/v1/registries/cocoapods.org/packages/KSCrash%2FReporting%2FFilters'
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal @package.id, actual_response['id']
    assert_equal 'KSCrash', actual_response['name']
    assert_equal 'pkg:cocoapods/KSCrash', actual_response['purl']
  end

  test 'get a cocoapods package by subspec name with unknown root is not found' do
    @registry = Registry.create(name: 'cocoapods.org', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get '/api/v1/registries/cocoapods.org/packages/MissingPod%2FSubspec'
    assert_response :not_found
  end

  test 'get a package with only deprecated versions' do
    @package.versions.create!(number: '1.0.0', published_at: 2.years.ago, status: 'deprecated')
    @package.versions.create!(number: '2.0.0', published_at: 1.year.ago, status: 'deprecated')
    @package.update_details

    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_nil actual_response['latest_release_number']
    assert_equal '2.0.0', actual_response['latest_published_release_number']
  end

  test 'lookup by name does not sync or run shell metacharacters in an R package name' do
    marker = Rails.root.join('tmp', "lookup-injection-#{SecureRandom.hex(4)}")
    name = "ggplot2/index.html?x=;touch #{marker};#"
    SyncPackageWorker.stubs(:perform_async).with { |id, sync_name| SyncPackageWorker.new.perform(id, sync_name) || true }

    %w[cran bioconductor].each do |ecosystem|
      registry = Registry.create(name: "#{ecosystem}.example", url: "https://#{ecosystem}.example", ecosystem: ecosystem)

      get lookup_api_v1_packages_path, params: { ecosystem: ecosystem, name: name }

      assert_response :success
      assert_empty registry.packages
    end

    assert_not_requested :any, /.*/
    refute File.exist?(marker)
  ensure
    FileUtils.rm_f(marker)
  end

  test 'lookup by name does not sync a name that is unsafe in a URL' do
    SyncPackageWorker.stubs(:perform_async).with { |id, sync_name| SyncPackageWorker.new.perform(id, sync_name) || true }
    registry = Registry.create(name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage')

    ['aeson?x=1', 'aeson#x', 'aes%6Fn'].each do |name|
      get lookup_api_v1_packages_path, params: { ecosystem: 'hackage', name: name }
      assert_response :success
    end

    assert_empty registry.packages
    assert_not_requested :any, /.*/
  end

  test 'registry lookup intersects the route with the PURL registries' do
    first, second = create_alpine_packages
    path = lookup_api_v1_registry_path(id: second.registry.name)

    get path, params: { purl: 'pkg:apk/alpine/curl' }
    assert_response :success
    assert_equal [second.id], response.parsed_body.pluck('id')

    SyncPackageWorker.expects(:perform_async).never
    get path, params: { purl: first.purl }
    assert_response :success
    assert_empty response.parsed_body
  end

  test 'registry lookup queues a missing package only in the requested registry' do
    second = Registry.create!(name: 'other.example', ecosystem: 'cargo', url: 'https://other.example')
    path = lookup_api_v1_registry_path(id: second.name)
    SyncPackageWorker.expects(:perform_async).with(second.id, 'missing').once
    get path, params: { purl: 'pkg:cargo/missing' }
    assert_response :success
    assert_empty response.parsed_body

    get path, params: { purl: "pkg:cargo/missing?repository_url=#{@registry.url}" }
    assert_response :success
    assert_empty response.parsed_body
  end

  test 'lookup by purl' do
    get lookup_api_v1_packages_path(purl: 'pkg:cargo/rand@0.8.0')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'lookup by repository_url also matches the upstream repository of debian packages' do
    debian = Registry.create!(name: 'debian-13', url: 'https://packages.debian.org/trixie', ecosystem: 'debian', metadata: { 'codename' => 'trixie' })
    deb_package = debian.packages.create!(name: 'ruby-rack', ecosystem: 'debian', repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack',
                                          metadata: { 'upstream_repository_url' => 'https://github.com/rack/rack' })
    gem = @registry.packages.create!(name: 'rack', ecosystem: 'cargo', repository_url: 'https://github.com/rack/rack')

    get lookup_api_v1_packages_path, params: { repository_url: 'https://github.com/Rack/Rack' }
    assert_response :success
    assert_equal [deb_package.id, gem.id].sort, Oj.load(@response.body).map { |package| package['id'] }.sort

    get lookup_api_v1_packages_path, params: { repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack' }
    assert_equal [deb_package.id], Oj.load(@response.body).map { |package| package['id'] }

    get lookup_api_v1_packages_path, params: { repository_url: 'https://github.com/rack/rack', ecosystem: 'debian' }
    assert_equal [deb_package.id], Oj.load(@response.body).map { |package| package['id'] }
  end

  test 'lookup by oci purl matches the registry named in repository_url' do
    registry = Registry.create(name: 'ollama.com', url: 'https://ollama.com', ecosystem: 'ollama', default: true)
    package = registry.packages.create(ecosystem: 'ollama', name: 'all-minilm')

    get lookup_api_v1_packages_path, params: { purl: 'pkg:oci/all-minilm?repository_url=registry.ollama.ai/library/all-minilm&tag=latest' }

    assert_response :success
    assert_equal [package.id], Oj.load(@response.body).pluck('id')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:oci/all-minilm?repository_url=registry.ollama.ai/library/all-minilm&tag=latest'] }

    assert_response :success
    assert_equal [package.id], Oj.load(@response.body).pluck('id')

    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      [
        'pkg:oci/all-minilm?repository_url=ghcr.io/someone/all-minilm',
        'pkg:oci/all-minilm?repository_url=registry.ollama.ai/library/llama3',
        'pkg:oci/all-minilm',
        'pkg:oci/nginx'
      ].each do |purl|
        get lookup_api_v1_packages_path, params: { purl: purl }

        assert_response :success
        assert_empty Oj.load(@response.body), purl

        post bulk_lookup_api_v1_packages_path, params: { purls: [purl] }

        assert_response :success
        assert_empty Oj.load(@response.body), purl
      end
    end
  end

  test 'RPM lookup scopes the binary name to the requested distribution and release' do
    packages = %w[fedora-44 fedora-45 epel-10].map do |name|
      distro, version = name.split('-')
      url = "https://mirror.example/#{name}"
      registry = Registry.create!(name: name, url: url, ecosystem: 'rpm', version: version,
        metadata: { distro: distro, repositories: { os: url } })
      registry.packages.create!(name: 'curl', ecosystem: 'rpm', metadata: { architecture: 'x86_64', repository: 'os' })
    end

    get lookup_api_v1_packages_path, params: { purl: packages.first.purl }
    assert_response :success
    assert_equal [packages.first.id], Oj.load(@response.body).pluck('id')

    get lookup_api_v1_packages_path, params: { purl: packages.first.purl, compact: true }
    assert_response :success
    assert_equal ['pkg:rpm/fedora/curl?arch=x86_64&distro=fedora-44'], response.parsed_body.pluck('purl')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:rpm/fedora/curl'] }
    assert_response :success
    assert_equal packages.first(2).map(&:id).sort, Oj.load(@response.body).pluck('id').sort
  end

  test 'API and HTML lookup use distro to select the Alpine package registry' do
    packages = create_alpine_packages
    purl = 'pkg:apk/alpine/curl@8.5.0-r0?arch=x86_64&distro=alpine-3.19'

    get lookup_api_v1_packages_path, params: { purl: purl }

    assert_response :success
    actual_response = Oj.load(@response.body)
    assert_equal [packages.first.id], actual_response.pluck('id')
    assert_equal packages.first.registry.name, actual_response.first.dig('registry', 'name')

    get packages_lookup_path, params: { purl: 'pkg:apk/alpine/curl@8.5.0-r0?arch=x86_64&distro=alpine-3.21' }

    assert_redirected_to registry_package_path(packages.last.registry, packages.last)
  end

  test 'lookup does not enqueue a sync when PURL qualifiers or namespace match no registry' do
    packages = create_alpine_packages
    purls = [
      'pkg:apk/alpine/curl@8.5.0-r0?arch=x86_64&distro=alpine-3.18',
      "pkg:apk/alpine/curl@8.5.0-r0?distro=alpine-3.19&repository_url=#{packages.last.registry.url}",
      'pkg:apk/unknown/curl@8.5.0-r0?distro=alpine-3.19',
      'pkg:cargo/rand@0.8.0?distro=x'
    ]

    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      purls.each do |purl|
        get lookup_api_v1_packages_path, params: { purl: purl }

        assert_response :success
        assert_empty Oj.load(@response.body), purl
      end
    end
  end

  test 'lookup skips single-package jobs for batch registries' do
    packages = create_alpine_packages
    registry = packages.last.registry
    SyncPackageWorker.expects(:perform_async).never
    purl = 'pkg:apk/alpine/not-yet-indexed?arch=x86_64&distro=alpine-3.21'

    [{ purl: purl }, { purl: "#{purl}&repository_url=#{registry.url}" },
     { ecosystem: 'alpine', name: 'not-yet-indexed' }].each do |query|
      get lookup_api_v1_packages_path, params: query

      assert_response :success
      assert_empty Oj.load(@response.body)
    end
  end

  test 'lookup by name and ecosystem only matches packages in that ecosystem' do
    other = Registry.create(name: 'npmjs.org', url: 'https://npmjs.org', ecosystem: 'npm')
    other.packages.create(ecosystem: 'npm', name: 'rand')

    get lookup_api_v1_packages_path, params: { ecosystem: 'cargo', name: 'rand' }
    assert_response :success
    assert_equal [@package.id], Oj.load(@response.body).pluck('id')

    get lookup_api_v1_packages_path, params: { ecosystem: 'unknown', name: 'rand' }
    assert_response :success
    assert_empty Oj.load(@response.body)
  end

  test 'lookup returns bad request without a package selector' do
    get lookup_api_v1_packages_path(ecosystem: 'docker')
    assert_response :bad_request

    actual_response = Oj.load(@response.body)

    assert_equal 'Missing repository_url, purl or name parameter', actual_response['error']
  end

  test 'lookup by julia purl returns the uuid-qualified purl' do
    registry = Registry.create(default: true, name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia')
    registry.packages.create(ecosystem: 'julia', name: 'Dates', metadata: { 'uuid' => 'ade2ca70-3891-5945-98fb-dc099432e06a' })

    ['pkg:julia/Dates', 'pkg:julia/Dates?uuid=ade2ca70-3891-5945-98fb-dc099432e06a'].each do |purl|
      get lookup_api_v1_packages_path(purl: purl)
      assert_response :success

      actual_response = Oj.load(@response.body)
      assert_equal 1, actual_response.length
      assert_equal 'pkg:julia/Dates?uuid=ade2ca70-3891-5945-98fb-dc099432e06a', actual_response.first['purl']
    end
  end

  test 'lookup by purl with array returns 422' do
    get lookup_api_v1_packages_path(purl: ['pkg:npm/lodash', 'pkg:gem/rails'])
    assert_response :unprocessable_content
    actual_response = Oj.load(@response.body)
    assert_match 'bulk_lookup', actual_response['error']
  end

  test 'lookup by purl without the pkg scheme returns 422' do
    get lookup_api_v1_packages_path(purl: 'garbage')

    assert_response :unprocessable_content
    actual_response = Oj.load(@response.body)

    assert_equal 'Invalid PURL format: garbage', actual_response['error']
  end

  test 'lookup by purl without a required namespace returns 422' do
    Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven', default: true)

    get lookup_api_v1_packages_path(purl: 'pkg:maven/junit')

    assert_response :unprocessable_content
    assert_equal 'Invalid PURL format: pkg:maven/junit', Oj.load(@response.body)['error']
  end

  test 'lookup by golang purl without a namespace returns 422' do
    Registry.create!(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    Registry.any_instance.expects(:sync_package_async).never

    get lookup_api_v1_packages_path(purl: 'pkg:golang/stdlib@1.21.0')

    assert_response :unprocessable_content
    assert_equal 'Invalid PURL format: pkg:golang/stdlib@1.21.0', Oj.load(@response.body)['error']
  end

  test 'lookup by purl with missing type' do
    invalid_purl = 'pkg:/software.amazon.awssdk%3Ametrics-spi'
  
    get lookup_api_v1_packages_path(purl: invalid_purl)
  
    assert_response :unprocessable_content
    actual_response = Oj.load(@response.body)
  
    assert_equal 'Invalid PURL format: pkg:/software.amazon.awssdk%3Ametrics-spi', actual_response['error']
  end

  test 'lookup by purl accepts the legacy and current Open VSX purl types' do
    @registry = Registry.create(name: 'open-vsx.org', url: 'https://open-vsx.org', ecosystem: 'openvsx', default: true)
    @package = @registry.packages.create(ecosystem: 'openvsx', name: 'redhat/vscode-yaml')

    ['pkg:openvsx/redhat/vscode-yaml', 'pkg:vscode-extension/redhat/vscode-yaml', 'pkg:vscode-extension/redhat/vscode-yaml?repository_url=https://open-vsx.org'].each do |purl|
      get lookup_api_v1_packages_path(purl: purl)
      assert_response :success
      actual_response = Oj.load(@response.body)
      assert_equal 1, actual_response.length, purl
      assert_equal @package.name, actual_response.first['name'], purl
      assert_equal 'pkg:vscode-extension/redhat/vscode-yaml?repository_url=https://open-vsx.org', actual_response.first['purl'], purl
    end
  end

  test 'lookup by purl github actions' do
    @registry = Registry.create(name: 'github actions', url: 'https://github.com/marketplace/actions/', ecosystem: 'actions')
    @package = @registry.packages.create(ecosystem: 'actions', name: 'actions/checkout')

    get lookup_api_v1_packages_path(purl: 'pkg:githubactions/actions/checkout@v4')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'generated PURLs resolve back to distinct nested GitHub Actions packages' do
    registry = Registry.create!(name: 'github actions', url: 'https://actions.io', ecosystem: 'actions', default: true)
    packages = ['github/gh-aw/actions/setup', 'github/gh-aw-actions/setup'].map do |name|
      registry.packages.create!(ecosystem: 'actions', name: name)
    end

    packages.each do |package|
      get lookup_api_v1_registry_path(id: registry.name), params: { ecosystem: 'actions', name: package.name }
      assert_response :success
      result = Oj.load(response.body).sole
      assert_equal package.id, result['id']
      assert_equal "pkg:githubactions/#{package.name}", result['purl']

      get lookup_api_v1_packages_path, params: { purl: result['purl'] }
      assert_response :success
      assert_equal [package.id], Oj.load(response.body).pluck('id')
    end
  end

  test 'bulk PURL lookup resolves distinct nested GitHub Actions packages' do
    registry = Registry.create!(name: 'github actions', url: 'https://actions.io', ecosystem: 'actions', default: true)
    packages = ['github/gh-aw/actions/setup', 'github/gh-aw-actions/setup'].map do |name|
      registry.packages.create!(ecosystem: 'actions', name: name)
    end

    post bulk_lookup_api_v1_packages_path, params: { purls: packages.map(&:purl) }

    assert_response :success
    assert_equal packages.map(&:id).sort, Oj.load(response.body).pluck('id').sort
  end

  test 'lookup by purl maven' do
    @registry = Registry.create(name: 'maven', url: 'https://mvnrepository.com/', ecosystem: 'maven')
    @package = @registry.packages.create(ecosystem: 'maven', name: 'org.apache.commons:commons-lang3')

    get lookup_api_v1_packages_path(purl: 'pkg:maven/org.apache.commons/commons-lang3@3.11')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'Chocolatey package and bulk lookups resolve mixed-case IDs' do
    registry = Registry.create!(name: 'community.chocolatey.org', url: 'https://community.chocolatey.org', ecosystem: 'chocolatey', default: true)
    package = registry.packages.create!(ecosystem: 'chocolatey', name: 'adobeair')

    get lookup_api_v1_registry_path(id: registry.name), params: { name: 'AdobeAIR' }
    assert_response :success
    assert_equal [package.id], Oj.load(response.body).pluck('id')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:chocolatey/AdobeAIR'] }
    assert_response :success
    assert_equal [package.id], Oj.load(response.body).pluck('id')
  end

  test 'lookup by alpm purl drops distro namespace and searches all arch registries' do
    official = Registry.create!(name: 'archlinux.org', url: 'https://archlinux.org', ecosystem: 'arch', default: true, metadata: { 'kind' => 'official' })
    aur = Registry.create!(name: 'aur.archlinux.org', url: 'https://aur.archlinux.org', ecosystem: 'arch', default: false, metadata: { 'kind' => 'aur' })
    package = aur.packages.create!(ecosystem: 'arch', name: 'yay')

    get lookup_api_v1_packages_path(purl: 'pkg:alpm/arch/yay@12.5.7-1?arch=x86_64')
    assert_response :success
    actual_response = Oj.load(@response.body)
    assert_equal 1, actual_response.length
    assert_equal 'yay', actual_response.first['name']

    official_package = official.packages.create!(ecosystem: 'arch', name: 'yay')
    get lookup_api_v1_packages_path(purl: 'pkg:alpm/arch/yay?distro=arch-rolling')
    assert_response :success
    assert_equal [package.id, official_package.id].sort, Oj.load(@response.body).pluck('id').sort

    post bulk_lookup_api_v1_packages_path, params: { purls: ["#{package.purl}&distro=arch-rolling", 'pkg:alpm/arch/yay?distro=alpine-3.19'] }
    assert_response :success
    assert_equal [package.id], Oj.load(@response.body).pluck('id')
  end

  test 'bulk lookup scopes Debian and Alpine packages to the requested distribution and release' do
    alpine = create_alpine_packages
    debian = Registry.create!(name: 'debian', url: 'https://packages.debian.org', ecosystem: 'debian', version: '12')
    ubuntu = Registry.create!(name: 'ubuntu', url: 'https://packages.ubuntu.com', ecosystem: 'ubuntu')
    package = debian.packages.create!(ecosystem: 'debian', name: 'curl')
    ubuntu.packages.create!(ecosystem: 'ubuntu', name: 'curl')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:deb/debian/curl@8.5.0-2?distro=debian-12', 'pkg:apk/alpine/curl?distro=alpine-3.19'] }
    assert_response :success
    actual_response = Oj.load(@response.body)
    assert_equal [package.id, alpine.first.id].sort, actual_response.pluck('id').sort
  end

  test 'lookup by purl with repository_url qualifier returns only packages from specified registry' do
    # Create two Maven registries
    @maven_central = Registry.create(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven', default: true)
    @maven_google = Registry.create(name: 'maven.google.com', url: 'https://maven.google.com', ecosystem: 'maven', default: false)

    # Create the same package in both registries
    @package_central = @maven_central.packages.create(ecosystem: 'maven', name: 'com.example:library')
    @package_google = @maven_google.packages.create(ecosystem: 'maven', name: 'com.example:library')

    # Lookup by PURL with repository_url qualifier for maven.google.com
    get lookup_api_v1_packages_path(purl: 'pkg:maven/com.example/library@1.0?repository_url=https://maven.google.com')
    assert_response :success

    actual_response = Oj.load(@response.body)

    # Should return only the package from maven.google.com
    assert_equal 1, actual_response.length
    assert_equal 'maven.google.com', actual_response.first['registry']['name']
    assert_equal 'com.example:library', actual_response.first['name']
  end

  test 'lookup by purl without repository_url qualifier returns packages from all registries' do
    # Create two Maven registries
    @maven_central = Registry.create(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven', default: true)
    @maven_google = Registry.create(name: 'maven.google.com', url: 'https://maven.google.com', ecosystem: 'maven', default: false)

    # Create the same package in both registries
    @package_central = @maven_central.packages.create(ecosystem: 'maven', name: 'com.example:another')
    @package_google = @maven_google.packages.create(ecosystem: 'maven', name: 'com.example:another')

    # Lookup by PURL without repository_url qualifier
    get lookup_api_v1_packages_path(purl: 'pkg:maven/com.example/another@1.0')
    assert_response :success

    actual_response = Oj.load(@response.body)

    # Should return packages from both registries
    assert_equal 2, actual_response.length
    registry_names = actual_response.map { |p| p['registry']['name'] }.sort
    assert_equal ['maven.google.com', 'repo1.maven.org'], registry_names
  end

  test 'lookup by purl with repository_url qualifier normalizes URLs with trailing slashes' do
    # Create registry with trailing slash
    @maven_jitpack = Registry.create(name: 'jitpack.io', url: 'https://jitpack.io/', ecosystem: 'maven', default: false)
    @maven_central = Registry.create(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven', default: true)

    # Create packages
    @package_jitpack = @maven_jitpack.packages.create(ecosystem: 'maven', name: 'com.github:test')
    @package_central = @maven_central.packages.create(ecosystem: 'maven', name: 'com.github:test')

    # Lookup by PURL with repository_url WITHOUT trailing slash (should still match)
    get lookup_api_v1_packages_path(purl: 'pkg:maven/com.github/test@1.0?repository_url=https://jitpack.io')
    assert_response :success

    actual_response = Oj.load(@response.body)

    # Should return only the jitpack package due to URL normalization
    assert_equal 1, actual_response.length
    assert_equal 'jitpack.io', actual_response.first['registry']['name']
  end

  test 'lookup by purl cocoapods with + in name' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'UIView+BooleanAnimations')

    get lookup_api_v1_packages_path(purl: 'pkg:cocoapods/UIView%2BBooleanAnimations')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'lookup by purl resolves cocoapods subspec to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods', default: true)
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    ['pkg:cocoapods/KSCrash%2FReporting%2FFilters', 'pkg:cocoapods/KSCrash%2FReporting%2FFilters@1.17.6', 'pkg:cocoapods/KSCrash/Reporting/Filters'].each do |purl|
      get lookup_api_v1_packages_path(purl: purl)
      assert_response :success

      actual_response = Oj.load(@response.body)

      assert_equal 1, actual_response.length, purl
      assert_equal @package.name, actual_response.first['name'], purl
      assert_equal 'pkg:cocoapods/KSCrash', actual_response.first['purl'], purl
    end
  end

  test 'lookup by purl resolves deeply nested cocoapods subspecs to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods', default: true)
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get lookup_api_v1_packages_path(purl: 'pkg:cocoapods/KSCrash%2FReporting%2FFilters%2FBase')
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'lookup by purl cocoapods subspec with unknown root stays empty and syncs the root' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')

    Registry.any_instance.expects(:sync_package_async).with('MissingPod').once

    get lookup_api_v1_packages_path(purl: 'pkg:cocoapods/MissingPod%2FSubspec')
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'lookup by purl cocoapods unencoded subspec with unknown root stays empty and syncs the root' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')

    Registry.any_instance.expects(:sync_package_async).with('MissingPod').once

    get lookup_api_v1_packages_path(purl: 'pkg:cocoapods/MissingPod/Subspec')
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'lookup by name resolves cocoapods subspec to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get lookup_api_v1_packages_path, params: { ecosystem: 'cocoapods', name: 'KSCrash/Reporting/Filters' }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'lookup by name with an unknown ecosystem still syncs the original name' do
    Registry.create(name: 'unknown.example', url: 'https://unknown.example/', ecosystem: 'unknown')

    Registry.any_instance.expects(:sync_package_async).with('SomePackage').once

    get lookup_api_v1_packages_path, params: { ecosystem: 'unknown', name: 'SomePackage' }
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'lookup by name cocoapods subspec with unknown root syncs the root name' do
    Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')

    Registry.any_instance.expects(:sync_package_async).with('MissingPod').once

    get lookup_api_v1_packages_path, params: { ecosystem: 'cocoapods', name: 'MissingPod/Subspec' }
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'lookup by name with wrong case cocoapods root does not match' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    get lookup_api_v1_packages_path, params: { ecosystem: 'cocoapods', name: 'kscrash/Reporting/Filters' }
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'lookup by purl npm namespace' do
    @registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    @package = @registry.packages.create(ecosystem: 'npm', name: '@loaders.gl/core', namespace: 'loaders.gl')

    get lookup_api_v1_packages_path(purl: 'pkg:npm/@loaders.gl/core')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'Docker PURLs distinguish the same image on Hub and Quay in single and bulk lookup' do
    hub = Registry.create!(name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker', default: true)
    quay = Registry.create!(name: 'quay.io', url: 'https://quay.io', ecosystem: 'docker')
    assert_empty Registry.supports_scheduled_sync.where(id: [hub.id, quay.id])
    images = [hub, quay].map { |registry| registry.packages.create!(ecosystem: 'docker', name: 'library/python') }

    [images.first.purl, images.last.purl, 'pkg:docker/python'].zip([images.first, images.last, images.first]).each do |purl, image|
      get lookup_api_v1_packages_path, params: { purl: purl }
      assert_response :success
      assert_equal [image.id], Oj.load(response.body).pluck('id')

      post bulk_lookup_api_v1_packages_path, params: { purls: [purl] }
      assert_response :success
      assert_equal [image.id], Oj.load(response.body).pluck('id')
    end
  end

  test 'lookup by purl docker no namespace' do
    @registry = Registry.create(name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker')
    @package = @registry.packages.create(ecosystem: 'docker', name: 'library/python', namespace: 'library')

    get lookup_api_v1_packages_path(purl: 'pkg:docker/python')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'lookup by purl github' do
    @registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    @package = @registry.packages.create(ecosystem: 'npm', name: '@loaders.gl/core', namespace: 'loaders.gl', repository_url: 'https://github.com/visgl/loaders.gl')

    get lookup_api_v1_packages_path(purl: 'pkg:github/visgl/loaders.gl')
    assert_response :success
    assert_template 'packages/lookup', file: 'packages/lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], @package.name
  end

  test 'compact bulk lookup returns the same package as compact lookup for each input type' do
    @package.update!(repository_url: 'https://github.com/rust-random/rand', dependent_repos_count: 123,
      dependent_packages_count: 45, repo_metadata: {id: 12, fork: false, tags: [{name: 'v1'}]})
    get lookup_api_v1_packages_path(purl: @package.purl, compact: true)
    assert_response :success
    expected = response.parsed_body
    assert_equal [@package.id, @package.purl, 123, 45],
      expected.first.values_at('id', 'purl', 'dependent_repos_count', 'dependent_packages_count')

    [{purls: [@package.purl]}, {names: [@package.name]}, {repository_urls: [@package.repository_url]}].each do |input|
      assert_no_queries_match(/FROM "(maintainerships|maintainers)"/) do
        post bulk_lookup_api_v1_packages_path(compact: true), params: input.merge(ecosystem: 'cargo'), as: :json
      end
      assert_response :success
      assert_equal expected, response.parsed_body
    end
  end

  test 'bulk lookup accepts a JSON compact boolean and gives the query parameter precedence' do
    input = {purls: [@package.purl]}
    post bulk_lookup_api_v1_packages_path(compact: true), params: input, as: :json
    assert_response :success
    expected = response.parsed_body

    assert_no_queries_match(/FROM "(maintainerships|maintainers)"/) do
      post bulk_lookup_api_v1_packages_path, params: input.merge(compact: true), as: :json
    end
    assert_response :success
    assert_equal expected, response.parsed_body

    post bulk_lookup_api_v1_packages_path, params: input.merge(compact: false), as: :json
    assert_response :success
    assert response.parsed_body.first.key?('maintainers')

    post bulk_lookup_api_v1_packages_path(compact: false), params: input.merge(compact: true), as: :json
    assert_response :success
    assert response.parsed_body.first.key?('maintainers')
  end

  test 'bulk_lookup by purls' do
    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:cargo/rand'] }
    assert_response :success
    assert_template 'packages/bulk_lookup', file: 'packages/bulk_lookup.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
    assert_equal @package.metadata, actual_response.first.fetch('metadata')
    assert_equal @registry.ecosystem, actual_response.first.fetch('registry').fetch('ecosystem')
  end

  test 'bulk_lookup by multiple purls' do
    second_package = @registry.packages.create(ecosystem: 'cargo', name: 'serde')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:cargo/rand', 'pkg:cargo/serde'] }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 2, actual_response.length
    names = actual_response.map { |p| p['name'] }
    assert_includes names, 'rand'
    assert_includes names, 'serde'
  end

  test 'bulk_lookup by repository_urls' do
    @package.update(repository_url: 'https://github.com/rust-random/rand')

    post bulk_lookup_api_v1_packages_path, params: { repository_urls: 'https://github.com/rust-random/rand' }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'bulk_lookup by repository_urls array' do
    @package.update(repository_url: 'https://github.com/rust-random/rand')
    other = @registry.packages.create(ecosystem: @registry.ecosystem, name: 'serde', repository_url: 'https://github.com/Serde-rs/Serde')

    post bulk_lookup_api_v1_packages_path, params: { repository_urls: ['https://github.com/rust-random/rand', 'https://github.com/serde-rs/serde'] }
    assert_response :success

    names = Oj.load(@response.body).pluck('name')
    assert_equal 2, names.length
    assert_includes names, @package.name
    assert_includes names, other.name
  end

  test 'bulk_lookup by names' do
    post bulk_lookup_api_v1_packages_path, params: { names: ['rand'] }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'bulk_lookup by purls resolves cocoapods subspecs to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')
    @registry.packages.create(ecosystem: 'cocoapods', name: 'Other')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:cocoapods/KSCrash%2FReporting%2FFilters', 'pkg:cocoapods/KSCrash/Reporting'] }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'Homebrew name and PURL lookups distinguish formulae from casks' do
    casks = Registry.create!(name: 'homebrew-cask', url: 'https://formulae.brew.sh/cask/', ecosystem: 'homebrew', metadata: { 'kind' => 'cask' })
    formulae = Registry.create!(name: 'formulae.brew.sh', url: 'https://formulae.brew.sh', ecosystem: 'homebrew', default: true)
    cask = casks.packages.create!(name: 'codex', ecosystem: 'homebrew')
    formula = formulae.packages.create!(name: 'codex', ecosystem: 'homebrew')

    get lookup_api_v1_packages_path, params: { ecosystem: 'homebrew', name: 'codex' }
    assert_response :success
    assert_equal [formula.id], response.parsed_body.pluck('id')

    post bulk_lookup_api_v1_packages_path, params: { ecosystem: 'homebrew', names: ['codex'] }
    assert_response :success
    assert_equal [formula.id], response.parsed_body.pluck('id')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:brew/acme/tools/codex'] }
    assert_response :success
    assert_empty response.parsed_body

    { 'pkg:brew/codex' => formula, cask.purl => cask }.each do |purl, package|
      post bulk_lookup_api_v1_packages_path, params: { purls: [purl] }
      assert_response :success
      assert_equal [package.id], response.parsed_body.pluck('id')
    end
  end

  test 'bulk_lookup by purls keeps other ecosystems unaffected' do
    @cocoapods_registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @cocoapods_registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:cargo/rand', 'pkg:cocoapods/KSCrash%2FReporting%2FFilters'] }
    assert_response :success

    names = Oj.load(@response.body).pluck('name')

    assert_equal 2, names.length
    assert_includes names, 'rand'
    assert_includes names, 'KSCrash'
  end

  test 'bulk_lookup by names resolves cocoapods subspecs to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    post bulk_lookup_api_v1_packages_path, params: { names: ['KSCrash/Reporting/Filters'], ecosystem: 'cocoapods' }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal @package.name, actual_response.first['name']
  end

  test 'bulk_lookup by a single name string resolves cocoapods subspecs to the root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    post bulk_lookup_api_v1_packages_path, params: { names: 'KSCrash/Reporting/Filters', ecosystem: 'cocoapods' }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal [@package.id], actual_response.pluck('id')
  end

  test 'bulk_lookup accepts a single name string without an ecosystem' do
    post bulk_lookup_api_v1_packages_path, params: { names: @package.name }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal [@package.id], actual_response.pluck('id')
  end

  test 'bulk_lookup preserves exact ecosystem names alongside normalized ones' do
    swiftpm_registry = Registry.create(name: 'swiftpm', url: 'https://swiftpm.dev', ecosystem: 'swiftpm')
    swiftpm_package = swiftpm_registry.packages.create(name: 'github.com/groue/GRDB.swift', ecosystem: 'swiftpm')

    post bulk_lookup_api_v1_packages_path, params: { names: ['github.com/groue/GRDB.swift'], ecosystem: 'swiftpm' }
    assert_response :success

    ids = Oj.load(@response.body).pluck('id')
    assert_includes ids, swiftpm_package.id
  end

  test 'bulk_lookup with empty purls and ecosystem returns an empty result' do
    Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')

    post bulk_lookup_api_v1_packages_path, params: { purls: [], ecosystem: 'cocoapods' }
    assert_response :success

    assert_empty Oj.load(@response.body)
  end

  test 'bulk_lookup by github purl with ecosystem filter narrows results' do
    npm_registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    npm_package = npm_registry.packages.create(name: 'rand-js', ecosystem: 'npm', repository_url: 'https://github.com/rust-random/rand')
    @package.update(repository_url: 'https://github.com/rust-random/rand')

    now = Time.current
    rows = (1..1000).map { |i| { registry_id: npm_registry.id, ecosystem: 'npm', name: "rand-fork-#{i}", repository_url: 'https://github.com/rust-random/rand', created_at: now, updated_at: now } }
    Package.insert_all(rows)

    post bulk_lookup_api_v1_packages_path, params: { purls: ['pkg:github/rust-random/rand'], ecosystem: 'cargo' }
    assert_response :success

    ids = Oj.load(@response.body).pluck('id')
    assert_includes ids, @package.id
    refute_includes ids, npm_package.id
  end

  test 'bulk_lookup with invalid purls returns empty result' do
    post bulk_lookup_api_v1_packages_path, params: { purls: ['invalid-purl'] }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 0, actual_response.length
  end

  test 'bulk_lookup returns error when more than 100 purls provided' do
    purls = (1..101).map { |i| "pkg:cargo/package#{i}" }

    post bulk_lookup_api_v1_packages_path, params: { purls: purls }
    assert_response :bad_request

    actual_response = Oj.load(@response.body)

    assert_equal "Maximum 100 PURLs allowed per request", actual_response['error']
  end

  test 'bulk_lookup filters by ecosystem' do
    npm_registry = Registry.create(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    npm_package = npm_registry.packages.create(ecosystem: 'npm', name: 'rand')

    post bulk_lookup_api_v1_packages_path, params: { names: ['rand'], ecosystem: 'npm' }
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal 1, actual_response.length
    assert_equal 'npm', actual_response.first['ecosystem']
  end

  test 'pings respect ranked cooldowns and enqueue refreshes without loading full packages' do
    @package.update_columns(last_synced_at: 13.hours.ago, rankings: {average: 0.5}, homepage: 'https://example.org/rand')
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, @package.id).once
    UpdateRepoMetadataWorker.expects(:perform_async).with(@package.id).once

    assert_no_queries_match(/SELECT "packages"\.\*/) do
      get ping_api_v1_registry_package_path(@registry, @package), headers: {'User-Agent' => 'repos.ecosyste.ms'}
      assert_response :success
    end
  end

  test 'a Repos ping still syncs a package with fresh repository metadata' do
    @package.update_columns(repository_url: 'https://github.com/rust-random/rand', repo_metadata_updated_at: 23.hours.ago)
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, @package.id).once
    UpdateRepoMetadataWorker.expects(:perform_async).never

    get ping_api_v1_registry_package_path(@registry, @package), headers: { 'User-Agent' => 'repos.ecosyste.ms' }
    assert_response :success
    assert_equal 'pong', response.parsed_body['message']
  end

  test 'a repository ping only refreshes missing or day-old metadata across matching packages' do
    freeze_time do
      url = 'https://github.com/rust-random/rand'
      @package.update_columns(repository_url: url, repo_metadata_updated_at: 1.hour.ago)
      stale = @registry.packages.create!(ecosystem: 'cargo', name: 'rand_core', repository_url: url, repo_metadata_updated_at: 24.hours.ago)
      missing = @registry.packages.create!(ecosystem: 'cargo', name: 'rand_chacha', repository_url: url)
      UpdateRepoMetadataWorker.expects(:perform_async).with(stale.id).once
      UpdateRepoMetadataWorker.expects(:perform_async).with(missing.id).once

      assert_no_queries_match(/SELECT "packages"\.\*/) do
        get ping_api_v1_packages_path(repository_url: url), headers: { 'User-Agent' => 'repos.ecosyste.ms' }
        assert_response :success
      end
    end
  end

  test 'ping all uses the same cooldown and enqueues advisories independently' do
    @package.update_columns(repository_url: 'https://github.com/rust-random/rand', last_synced_at: 13.hours.ago)
    SyncPackageByIdWorker.expects(:perform_async).never
    UpdateAdvisoriesWorker.expects(:perform_async).with(@package.id).once

    assert_no_queries_match(/SELECT "packages"\.\*/) do
      get ping_api_v1_packages_path(repository_url: @package.repository_url), headers: {'User-Agent' => 'advisories.ecosyste.ms'}
      assert_response :success
    end
  end

  test 'ping package' do
    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'Deno pings refresh repository metadata without scheduling package syncs' do
    registry = Registry.create!(name: 'deno.land', url: 'https://deno.land', ecosystem: 'deno')
    registry.packages.create!(name: 'oak', ecosystem: 'deno', status: 'removed')
    SyncPackageByIdWorker.expects(:perform_async).never
    SyncPackageWorker.expects(:perform_async).never
    Package.any_instance.expects(:update_repo_metadata_async).once

    %w[oak missing].each do |name|
      get ping_api_v1_registry_package_path(registry_id: registry.name, id: name),
          headers: { 'User-Agent' => 'repos.ecosyste.ms/1.0' }
      assert_response :success
      assert_equal 'pong', response.parsed_body['message']
    end
  end

  test 'ping package with repos.ecosyste.ms user agent' do
    # Mock the async methods to verify they're called
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_repo_metadata_async).once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name),
        headers: { 'User-Agent' => 'repos.ecosyste.ms/1.0' }
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping package with different user agent' do
    # Mock the async methods to verify sync is called but not update_repo_metadata_async
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_repo_metadata_async).never

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name),
        headers: { 'User-Agent' => 'other-service/1.0' }
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping nonexistent package' do
    Registry.any_instance.expects(:sync_package_async).with('nonexistent').once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: 'nonexistent')
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping cocoapods subspec syncs the indexed root pod' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash')

    Registry.any_instance.expects(:sync_package_async).never
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, @package.id).once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: 'KSCrash/Reporting/Filters')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping with an unknown ecosystem still enqueues the original name' do
    @registry = Registry.create(name: 'unknown.example', url: 'https://unknown.example/', ecosystem: 'unknown')

    Registry.any_instance.expects(:sync_package_async).with('SomePackage').once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: 'SomePackage')
    assert_response :success

    assert_equal 'pong', Oj.load(@response.body)['message']
  end

  test 'ping a recently synced exact package does not enqueue anything' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')
    @package = @registry.packages.create(ecosystem: 'cocoapods', name: 'KSCrash', last_synced_at: 1.minute.ago)

    Registry.any_instance.expects(:sync_package_async).never
    SyncPackageByIdWorker.expects(:perform_async).never

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: 'KSCrash')
    assert_response :success

    assert_equal 'pong', Oj.load(@response.body)['message']
  end

  test 'ping nonexistent cocoapods subspec enqueues the root name' do
    @registry = Registry.create(name: 'cocoapods', url: 'https://cocoapods.org/', ecosystem: 'cocoapods')

    Registry.any_instance.expects(:sync_package_async).with('MissingPod').once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: 'MissingPod/Subspec')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'bulk pings refresh stale repositories once and preserve URL fallback' do
    url = 'https://github.com/Org/Project'
    @package.update_columns(repository_url: url.downcase, repository_id: 42)
    @registry.packages.create!(name: 'second', ecosystem: 'cargo', repository_url: url, repository_id: 42)
    @registry.packages.create!(name: 'fresh', ecosystem: 'cargo', repository_url: url + '2', repository_id: 43,
      repo_metadata_updated_at: 1.hour.ago)
    fallback = @registry.packages.create!(name: 'fallback', ecosystem: 'cargo', repository_url: url, repository_id: 99)
    RefreshRepositoryWorker.expects(:perform_async).with(42, url).once
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, fallback.id).once
    UpdateRepoMetadataWorker.expects(:perform_async).with(fallback.id).once

    repo = {repository_id: 42, repository_url: url}
    assert_queries_match(/FROM "packages"/, count: 1) do
      post_pings([
        repo, repo.merge(repository_url: url.downcase), {repository_id: 43, repository_url: url + '2'}, {repository_id: 44, repository_url: url + '3'}
      ])
    end
    assert_equal 2, RepositoryPingWorker.jobs.size
    RepositoryPingWorker.drain
    assert_response :success
    assert_equal 'pong', response.parsed_body['message']
  end

  test 'bulk pings check 100 unmatched URLs in a single query' do
    repos = 100.times.map { |i| {repository_id: i + 1, repository_url: "https://github.com/org/repo#{i}"} }
    RepositoryPingWorker.expects(:perform_bulk).never
    assert_queries_match(/FROM "packages"/, count: 1) do
      post_pings(repos)
      assert_response :success
    end
  end

  test 'rejects invalid batches before queuing any work' do
    valid = {repository_id: 1, repository_url: 'https://github.com/org/project'}
    RepositoryRefresh.expects(:bulk_ping).never
    [[], [valid] * 101, [valid, {}], [valid.merge(repository_id: 0)], [valid.merge(repository_id: '1')], [valid.merge(repository_url: [])]].each do |batch|
      post_pings(batch)
      assert_response :bad_request
    end
  end

  test 'bulk pings require the Repos user agent' do
    RepositoryRefresh.expects(:bulk_ping).never
    post bulk_ping_api_v1_packages_path, as: :json, headers: { 'User-Agent' => 'advisories.ecosyste.ms' },
      params: { repositories: [{ repository_id: 1, repository_url: 'https://github.com/org/project' }] }
    assert_response :forbidden
  end

  test 'bulk pings combine IDs for a URL and preload registries for fallback packages' do
    url = 'https://github.com/org/project'
    @package.update_columns(repository_url: url, repository_id: 42)
    @registry.packages.create!(name: 'second', ecosystem: 'cargo', repository_url: url, repository_id: 43)
    RefreshRepositoryWorker.expects(:perform_async).with(42, url).once
    RefreshRepositoryWorker.expects(:perform_async).with(43, url).once
    2.times do |i|
      fallback = @registry.packages.create!(name: "fallback#{i}", ecosystem: 'cargo', repository_url: url)
      SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, fallback.id).once
      UpdateRepoMetadataWorker.expects(:perform_async).with(fallback.id).once
    end

    post_pings([{ repository_id: 42, repository_url: url }, { repository_id: 43, repository_url: url.upcase }])
    assert_response :success
    assert_equal 1, RepositoryPingWorker.jobs.size
    assert_queries_match(/FROM "registries"/, count: 1) { RepositoryPingWorker.drain }
  end

  test 'ping all packages by repository url' do
    @package.update(repository_url: 'https://github.com/rust-random/rand')
    
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_repo_metadata_async).never

    get ping_api_v1_packages_path(repository_url: 'https://github.com/rust-random/rand')
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping all packages by repository url with repos.ecosyste.ms user agent' do
    @package.update(repository_url: 'https://github.com/rust-random/rand')
    
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_repo_metadata_async).once

    get ping_api_v1_packages_path(repository_url: 'https://github.com/rust-random/rand'),
        headers: { 'User-Agent' => 'repos.ecosyste.ms/1.0' }
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping all packages without repository url' do
    get ping_api_v1_packages_path
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping package with advisories.ecosyste.ms user agent' do
    # Mock the async methods to verify they're called
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_advisories_async).once

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name),
        headers: { 'User-Agent' => 'advisories.ecosyste.ms/1.0' }
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'ping all packages by repository url with advisories.ecosyste.ms user agent' do
    @package.update(repository_url: 'https://github.com/rust-random/rand')
    
    Package.any_instance.expects(:sync_async).once
    Package.any_instance.expects(:update_advisories_async).once

    get ping_api_v1_packages_path(repository_url: 'https://github.com/rust-random/rand'),
        headers: { 'User-Agent' => 'advisories.ecosyste.ms/1.0' }
    assert_response :success
    
    actual_response = Oj.load(@response.body)
    assert_equal actual_response['message'], 'pong'
  end

  test 'list critical packages with sole maintainers' do
    maintainer = Maintainer.create(name: 'John Doe', uuid: SecureRandom.uuid, registry: @registry)
    
    critical_package = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'critical-sole-maintainer', 
      critical: true,
      maintainers_count: 1,
      downloads: 1000,
      dependent_packages_count: 5,
      dependent_repos_count: 10,
      issue_metadata: {
        'past_year_issue_authors_count' => 25,
        'past_year_pull_request_authors_count' => 12,
        'past_year_issues_count' => 50,
        'past_year_pull_requests_count' => 30,
        'maintainers' => [{'login' => 'test-maintainer'}],
        'active_maintainers' => [{'login' => 'test-maintainer'}],
        'dds' => 0.85
      }
    )
    critical_package.maintainers << maintainer
    
    non_critical_package = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'non-critical-package', 
      critical: false,
      maintainers_count: 1
    )

    get critical_sole_maintainers_api_v1_packages_path
    assert_response :success
    assert_template 'api/v1/packages/critical_sole_maintainers'
    
    actual_response = Oj.load(@response.body)
    
    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], 'critical-sole-maintainer'
  end

  test 'list critical packages with sole maintainers filtered by registry' do
    other_registry = Registry.create(name: 'pypi', url: 'https://pypi.org', ecosystem: 'pypi')
    maintainer1 = Maintainer.create(name: 'John Doe', uuid: SecureRandom.uuid, registry: @registry)
    maintainer2 = Maintainer.create(name: 'Jane Doe', uuid: SecureRandom.uuid, registry: other_registry)
    
    critical_package1 = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'critical-sole-maintainer-1', 
      critical: true,
      maintainers_count: 1,
      issue_metadata: {
        'maintainers' => [{'login' => 'test-maintainer'}],
        'dds' => 0.85
      }
    )
    critical_package1.maintainers << maintainer1
    
    critical_package2 = other_registry.packages.create(
      ecosystem: 'pypi', 
      name: 'critical-sole-maintainer-2', 
      critical: true,
      maintainers_count: 1,
      issue_metadata: {
        'maintainers' => [{'login' => 'test-maintainer-2'}],
        'dds' => 0.90
      }
    )
    critical_package2.maintainers << maintainer2

    get critical_sole_maintainers_api_v1_packages_path(registry: @registry.name)
    assert_response :success
    assert_template 'api/v1/packages/critical_sole_maintainers'
    
    actual_response = Oj.load(@response.body)
    
    assert_equal actual_response.length, 1
    assert_equal actual_response.first['name'], 'critical-sole-maintainer-1'
  end

  test 'list critical packages with sole maintainers sorted by downloads' do
    maintainer = Maintainer.create(name: 'John Doe', uuid: SecureRandom.uuid, registry: @registry)
    
    high_download_package = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'high-download-package', 
      critical: true,
      maintainers_count: 1,
      downloads: 5000,
      issue_metadata: {
        'maintainers' => [{'login' => 'high-maintainer'}],
        'dds' => 0.95
      }
    )
    high_download_package.maintainers << maintainer
    
    low_download_package = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'low-download-package', 
      critical: true,
      maintainers_count: 1,
      downloads: 1000,
      issue_metadata: {
        'maintainers' => [{'login' => 'low-maintainer'}],
        'dds' => 0.85
      }
    )
    low_download_package.maintainers << maintainer

    get critical_sole_maintainers_api_v1_packages_path
    assert_response :success
    assert_template 'api/v1/packages/critical_sole_maintainers'
    
    actual_response = Oj.load(@response.body)
    
    assert_equal actual_response.length, 2
    assert_equal actual_response.first['name'], 'high-download-package'
    assert_equal actual_response.second['name'], 'low-download-package'
  end

  test 'list critical packages with sole maintainers with custom sort' do
    maintainer = Maintainer.create(name: 'John Doe', uuid: SecureRandom.uuid, registry: @registry)
    
    package_a = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'a-package', 
      critical: true,
      maintainers_count: 1,
      downloads: 1000,
      issue_metadata: {
        'maintainers' => [{'login' => 'a-maintainer'}],
        'dds' => 0.85
      }
    )
    package_a.maintainers << maintainer
    
    package_z = @registry.packages.create(
      ecosystem: 'cargo', 
      name: 'z-package', 
      critical: true,
      maintainers_count: 1,
      downloads: 2000,
      issue_metadata: {
        'maintainers' => [{'login' => 'z-maintainer'}],
        'dds' => 0.90
      }
    )
    package_z.maintainers << maintainer

    get critical_sole_maintainers_api_v1_packages_path(sort: 'name', order: 'asc')
    assert_response :success
    assert_template 'api/v1/packages/critical_sole_maintainers'
    
    actual_response = Oj.load(@response.body)
    
    assert_equal actual_response.length, 2
    assert_equal actual_response.first['name'], 'a-package'
    assert_equal actual_response.second['name'], 'z-package'
  end

  test 'list packages for a nixpkgs registry' do
    nix_registry = Registry.create(name: 'nixpkgs-23.05', url: 'https://channels.nixos.org/nixos-23.05', ecosystem: 'nixpkgs', version: '23.05')
    nix_registry.packages.create(ecosystem: 'nixpkgs', name: 'python313Packages.numpy', metadata: { 'position' => 'pkgs/development/python-modules/numpy/2.nix:205' })

    get api_v1_registry_packages_path(registry_id: nix_registry.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 1, actual_response.length
    assert_equal 'python313Packages.numpy', actual_response.first['name']
  end

  test 'api response returns nil status for active packages' do
    @package.update_column(:status, 'active')
    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_nil actual_response['status']
  end

  test 'api response returns nil status for nil status packages' do
    @package.update_column(:status, nil)
    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_nil actual_response['status']
  end

  test 'api response returns removed status for removed packages' do
    @package.update_column(:status, 'removed')
    get api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 'removed', actual_response['status']
  end

  test 'get latest version for a package' do
    version = @package.versions.create(number: '1.0.0', published_at: 1.day.ago)
    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal '1.0.0', actual_response['number']
    assert_equal version.id, actual_response['id']
  end

  test 'get latest version returns latest stable version when pre-releases exist' do
    stable = @package.versions.create(number: '1.0.0', published_at: 2.days.ago, status: nil)
    prerelease = @package.versions.create(number: '2.0.0-beta.1', published_at: 1.day.ago, status: nil)
    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal '1.0.0', actual_response['number']
  end

  test 'get latest version returns 404 when package has no versions' do
    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :not_found
  end

  test 'get latest version for nonexistent package' do
    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: 'nonexistent')
    assert_response :not_found
  end

  test 'get latest version includes dependencies' do
    version = @package.versions.create(number: '1.0.0', published_at: 1.day.ago)
    version.dependencies.create(ecosystem: 'cargo', package_name: 'serde', requirements: '^1.0', kind: 'runtime')
    get latest_version_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 1, actual_response['dependencies'].length
    assert_equal 'serde', actual_response['dependencies'].first['package_name']
  end

  test 'get latest version for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )
    pypi_package.versions.create(number: '1.0.0', published_at: 1.day.ago)

    get latest_version_api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal '1.0.0', actual_response['number']
  end

  test 'get codemeta for a package' do
    get codemeta_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_template 'packages/codemeta', file: 'packages/codemeta.json.jbuilder'

    actual_response = Oj.load(@response.body)

    assert_equal actual_response['@context'], 'https://w3id.org/codemeta/3.0'
    assert_equal actual_response['@type'], 'SoftwareSourceCode'
    assert_equal actual_response['identifier'], @package.purl
    assert_equal actual_response['name'], @package.name
    assert_equal actual_response['applicationCategory'], @package.ecosystem
  end

  test 'get codemeta for package with full metadata' do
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
      normalized_licenses: ['MIT', 'Apache-2.0'],
      keywords_array: ['random', 'rng'],
      latest_release_number: '0.8.5',
      latest_release_published_at: 1.day.ago,
      first_release_published_at: 1.year.ago,
      dependent_repos_count: 100,
      repo_metadata: {
        'html_url' => 'https://github.com/rust-random/rand',
        'language' => 'Rust',
        'default_branch' => 'main',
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

    get codemeta_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)

    assert_equal actual_response['@context'], 'https://w3id.org/codemeta/3.0'
    assert_equal actual_response['@type'], 'SoftwareSourceCode'
    assert_equal actual_response['name'], 'rand'
    assert_equal actual_response['description'], 'A random number generator'
    assert_equal actual_response['version'], '0.8.5'
    assert_equal actual_response['codeRepository'], 'https://github.com/rust-random/rand'
    assert_equal actual_response['url'], 'https://rust-random.github.io/rand'
    assert_equal actual_response['issueTracker'], 'https://github.com/rust-random/rand/issues'
    assert_equal actual_response['keywords'], ['random', 'rng']
    assert_equal actual_response['license'], ['https://spdx.org/licenses/MIT', 'https://spdx.org/licenses/Apache-2.0']
    assert_equal actual_response['programmingLanguage']['@type'], 'ComputerLanguage'
    assert_equal actual_response['programmingLanguage']['name'], 'Rust'
    assert_equal actual_response['maintainer'].length, 1
    assert_equal actual_response['maintainer'].first['@type'], 'Person'
    assert_equal actual_response['maintainer'].first['name'], 'test-maintainer'
    assert_equal actual_response['maintainer'].first['url'], 'https://github.com/test-maintainer'
    assert_equal actual_response['author'].length, 1
    assert_equal actual_response['author'].first['name'], 'test-maintainer'
    assert_equal actual_response['copyrightHolder'].length, 1
    assert_equal actual_response['copyrightHolder'].first['name'], 'test-maintainer'
    assert_equal actual_response['developmentStatus'], 'active'
    assert_not_nil actual_response['dateCreated']
    assert_not_nil actual_response['dateModified']
    assert_not_nil actual_response['datePublished']
    assert_equal actual_response['copyrightYear'], 1.year.ago.year
    assert_equal actual_response['softwareVersion'], '0.8.5'
    assert_not_nil actual_response['sameAs']
    assert_includes actual_response['sameAs'], 'https://crates.io/crates/rand/'
    assert_equal actual_response['funder'].length, 1
    assert_equal actual_response['funder'].first['url'], 'https://github.com/sponsors/rust-random'
    assert_equal actual_response['https://www.w3.org/ns/activitystreams#likes'], 500
    assert_equal actual_response['https://forgefed.org/ns#forks'], 75
  end

  test 'codemeta download url comes from latest_release_number without loading all versions' do
    go_registry = Registry.create(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    go_package = go_registry.packages.create(ecosystem: 'go', name: 'buf.build/gen/go/acme/api/protocolbuffers/go', latest_release_number: 'v1.2.0')
    %w[v1.0.0 v1.1.0 v1.2.0].each { |number| go_package.versions.create(number: number, registry: go_registry) }

    Package.any_instance.expects(:latest_version).never

    get codemeta_api_v1_registry_package_path(registry_id: go_registry.name, id: go_package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 'https://proxy.golang.org/cached-only/buf.build/gen/go/acme/api/protocolbuffers/go/@v/v1.2.0.zip', actual_response['downloadUrl']
  end

  test 'codemeta download url falls back to latest_version when latest_release_number is unset' do
    go_registry = Registry.create(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    go_package = go_registry.packages.create(ecosystem: 'go', name: 'github.com/acme/tool')
    %w[v1.0.0 v1.1.0].each { |number| go_package.versions.create(number: number, registry: go_registry) }

    get codemeta_api_v1_registry_package_path(registry_id: go_registry.name, id: go_package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 'https://proxy.golang.org/cached-only/github.com/acme/tool/@v/v1.1.0.zip', actual_response['downloadUrl']
  end

  test 'get codemeta for pypi package with normalized name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'test-package',
      metadata: { 'normalized_name' => 'test-package' }
    )

    get codemeta_api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'test_package')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['name'], 'test-package'
  end

  test 'get pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal 'tomli-w', actual_response['name']
  end

  test 'get dependent_packages for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get dependent_packages_api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'dependent_packages defaults to latest versions only' do
    dependent = @registry.packages.create(name: 'needs-rand', ecosystem: @registry.ecosystem)
    old = dependent.versions.create(number: '1.0.0', latest: false)
    old.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_empty Oj.load(@response.body)

    latest = dependent.versions.create(number: '2.0.0', latest: true)
    latest.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    names = Oj.load(@response.body).map { |p| p['name'] }
    assert_includes names, 'needs-rand'
  end

  test 'dependent_packages with latest=false returns historical dependents' do
    dependent = @registry.packages.create(name: 'used-rand-once', ecosystem: @registry.ecosystem)
    old = dependent.versions.create(number: '1.0.0', latest: false)
    old.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, latest: 'false')
    assert_response :success
    names = Oj.load(@response.body).map { |p| p['name'] }
    assert_includes names, 'used-rand-once'
  end

  test 'dependent_packages serves from top_dependent_packages cache when available' do
    dep1 = @registry.packages.create(name: 'dep-one', ecosystem: @registry.ecosystem, downloads: 100)
    dep2 = @registry.packages.create(name: 'dep-two', ecosystem: @registry.ecosystem, downloads: 200)
    dep3 = @registry.packages.create(name: 'dep-three', ecosystem: @registry.ecosystem, downloads: 50)
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [dep2.id, dep1.id, dep3.id], updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', order: 'desc', per_page: 2)
    assert_response :success
    assert_equal 'top_dependent_packages', @response.headers['X-Source']

    names = Oj.load(@response.body).map { |p| p['name'] }
    assert_equal ['dep-two', 'dep-one'], names

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', order: 'desc', per_page: 2, compact: true)
    assert_equal 'top_dependent_packages', response.headers['X-Source']
    assert_equal names, response.parsed_body.pluck('name')
    refute response.parsed_body.first.key?('metadata')
  end

  test 'dependent_packages cache paginates within cached ids' do
    deps = 3.times.map { |i| @registry.packages.create(name: "dep#{i}", ecosystem: @registry.ecosystem) }
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: deps.map(&:id), updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', per_page: 2, page: 2)
    assert_response :success
    assert_equal 'top_dependent_packages', @response.headers['X-Source']

    names = Oj.load(@response.body).map { |p| p['name'] }
    assert_equal ['dep2'], names
  end

  test 'dependent_packages returns an empty cached page when page overflows' do
    dependent = @registry.packages.create(name: 'dep-one', ecosystem: @registry.ecosystem)
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [dependent.id], updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', page: 2)

    assert_response :success
    assert_equal [], Oj.load(@response.body)
  end

  test 'dependent_packages cache skipped when sort not cached' do
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [999], updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'name')
    assert_response :success
    assert_nil @response.headers['X-Source']
  end

  test 'dependent_packages cache skipped when filters present' do
    dep = @registry.packages.create(name: 'cached-dep', ecosystem: @registry.ecosystem)
    TopDependentPackage.create!(package_id: @package.id, sort: 'downloads', dependent_ids: [dep.id], updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'downloads', kind: 'runtime')
    assert_response :success
    assert_nil @response.headers['X-Source']
  end

  test 'dependent_packages cache skipped for rank with default desc order' do
    dep = @registry.packages.create(name: 'cached-dep', ecosystem: @registry.ecosystem)
    TopDependentPackage.create!(package_id: @package.id, sort: 'rank', dependent_ids: [dep.id], updated_at: Time.current)

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'rank')
    assert_response :success
    assert_nil @response.headers['X-Source']

    get dependent_packages_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, sort: 'rank', order: 'asc')
    assert_response :success
    assert_equal 'top_dependent_packages', @response.headers['X-Source']
  end

  test 'dependent_package_kinds defaults to latest versions only' do
    dependent = @registry.packages.create(name: 'needs-rand', ecosystem: @registry.ecosystem)
    old = dependent.versions.create(number: '1.0.0', latest: false)
    old.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_package_kinds_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_empty Oj.load(@response.body)

    latest = dependent.versions.create(number: '2.0.0', latest: true)
    latest.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'development')

    get dependent_package_kinds_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_equal({'development' => 1}, Oj.load(@response.body))
  end

  test 'dependent_package_kinds with latest=false counts historical dependents' do
    dependent = @registry.packages.create(name: 'used-rand-once', ecosystem: @registry.ecosystem)
    old = dependent.versions.create(number: '1.0.0', latest: false)
    old.dependencies.create(package_id: @package.id, package_name: @package.name, ecosystem: @registry.ecosystem, requirements: '>= 0', kind: 'runtime')

    get dependent_package_kinds_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name, latest: 'false')
    assert_response :success
    assert_equal({'runtime' => 1}, Oj.load(@response.body))
  end

  test 'get dependent_package_kinds for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get dependent_package_kinds_api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'related packages match repository IDs across renames and use URLs for unlinked packages' do
    url = 'https://github.com/rust-random/rand'
    @package.update!(repository_url: url, repo_metadata: {id: 5_000_000_000})
    renamed = @registry.packages.create!(name: 'old-name', ecosystem: 'cargo', repository_url: 'https://github.com/rust-lang/rand', repo_metadata: {id: 5_000_000_000})
    unlinked = @registry.packages.create!(name: 'unlinked', ecosystem: 'cargo', repository_url: url.upcase)
    different = @registry.packages.create!(name: 'different', ecosystem: 'cargo', repository_url: url, repo_metadata: {id: 42})
    other = Registry.create!(name: 'other.example', url: 'https://other.example', ecosystem: 'cargo')
    other.packages.create!(name: 'other', ecosystem: 'cargo', repo_metadata: {id: 5_000_000_000})

    [false, true].each do |compact|
      get related_packages_api_v1_registry_package_path(@registry, @package), params: {compact: compact}
      assert_response :success
      assert_equal [renamed.id, unlinked.id].sort, response.parsed_body.pluck('id').sort
    end

    get related_packages_api_v1_registry_package_path(@registry, unlinked)
    assert_equal [@package.id, different.id].sort, response.parsed_body.pluck('id').sort
  end

  test 'get related_packages for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )

    get related_packages_api_v1_registry_package_path(registry_id: pypi_registry.name, id: 'tomli_w')
    assert_response :success
  end

  test 'get codemeta for docker library package' do
    docker_registry = Registry.create(name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker')
    docker_package = docker_registry.packages.create(
      ecosystem: 'docker',
      name: 'library/python',
      namespace: 'library'
    )

    get codemeta_api_v1_registry_package_path(registry_id: docker_registry.name, id: 'python')
    assert_response :success

    actual_response = Oj.load(@response.body)
    assert_equal actual_response['name'], 'library/python'
  end

  test 'get codemeta omits fields when data is not present' do
    minimal_package = @registry.packages.create(
      ecosystem: 'cargo',
      name: 'minimal-package'
    )

    get codemeta_api_v1_registry_package_path(registry_id: @registry.name, id: minimal_package.name)
    assert_response :success

    actual_response = Oj.load(@response.body)

    # Should have required fields
    assert_equal actual_response['@context'], 'https://w3id.org/codemeta/3.0'
    assert_equal actual_response['@type'], 'SoftwareSourceCode'
    assert_equal actual_response['name'], 'minimal-package'
    assert_equal actual_response['applicationCategory'], 'cargo'
    assert_equal actual_response['runtimePlatform'], 'cargo'

    # Should not have optional fields when no explicit data
    assert_nil actual_response['description']
    assert_nil actual_response['version']
    assert_nil actual_response['softwareVersion']
    assert_nil actual_response['license']
    assert_nil actual_response['codeRepository']
    assert_nil actual_response['issueTracker']
    assert_nil actual_response['url']
    assert_nil actual_response['keywords']
    assert_nil actual_response['programmingLanguage']
    assert_nil actual_response['maintainer']
    assert_nil actual_response['author']
    assert_nil actual_response['copyrightHolder']
    assert_nil actual_response['dateCreated']
    assert_nil actual_response['dateModified']
    assert_nil actual_response['datePublished']
    assert_nil actual_response['copyrightYear']
    assert_nil actual_response['downloadUrl']
    assert_nil actual_response['funder']
    assert_nil actual_response['https://www.w3.org/ns/activitystreams#likes']
    assert_nil actual_response['https://forgefed.org/ns#forks']

    # Note: Some fields like sameAs and softwareHelp may be present for ecosystems
    # that have standard URL patterns (like cargo), so we don't assert they're nil
  end

  private

  def post_pings(repositories)
    post bulk_ping_api_v1_packages_path, as: :json, headers: { 'User-Agent' => 'repos.ecosyste.ms' },
      params: { repositories: repositories }
  end

  def create_alpine_packages
    ['3.19', '3.21'].map do |branch|
      registry = Registry.create!(name: "Alpine v#{branch}", url: "https://pkgs.alpinelinux.org/packages?branch=v#{branch}", ecosystem: 'alpine', version: "v#{branch}")
      package = registry.packages.create!(ecosystem: 'alpine', name: 'curl', metadata: { 'architecture' => 'x86_64', 'repository' => 'main' })
      package.versions.create!(number: '8.5.0-r0')
      package
    end
  end
end
