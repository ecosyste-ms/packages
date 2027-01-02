require "test_helper"

class HelmTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(name: 'Artifact Hub', url: 'https://artifacthub.io', ecosystem: 'helm', default: true)
    @ecosystem = Ecosystem::Helm.new(@registry)
    @package = Package.new(
      ecosystem: 'helm',
      name: 'prometheus-community/kube-prometheus-stack',
      namespace: 'prometheus-community',
      metadata: { 'repository_url' => 'https://prometheus-community.github.io/helm-charts' }
    )
    @version = @package.versions.build(number: '74.0.0')
    stub_request(:get, %r{\Ahttps://artifacthub\.io/api/v1/packages/helm/[^/]+/[^/]+/[^/]+\z})
      .to_return(status: 200, body: '{"content_url":"https://charts.example.com/chart.tgz","digest":"abc"}')
  end

  test 'a throttled chart version defers the import and other workers respect Retry-After' do
    @registry.save!
    url = "https://artifacthub.io/api/v1/packages/helm/#{@package.name}"
    stub_request(:get, url).to_return(body: file_fixture('helm/prometheus-community-kube-prometheus-stack'))
    stub_request(:get, %r{#{Regexp.escape(url)}/[^/]+$}).to_return(status: 429, headers: { 'Retry-After' => '300' })

    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, @package.name, true) }
    assert_in_delta 300, error.delay, 2
    assert_nil @registry.packages.find_by!(name: @package.name).last_synced_at
    cooldown = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, 'other/chart', true) }
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    assert_includes ignored, error.class.name
    assert_includes ignored, cooldown.class.name
    assert_not_requested :get, 'https://artifacthub.io/api/v1/packages/helm/other/chart'
  ensure
    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
  end

  test 'a dependency retry waits out a local cooldown with its original job and retry count' do
    @registry.save!
    package = @registry.packages.create!(name: 'foo/bar', ecosystem: 'helm')
    version = package.versions.create!(number: '1.0.0', registry_id: @registry.id)
    url = 'https://artifacthub.io/api/v1/packages/helm/foo/bar/1.0.0'
    stub_request(:get, url).to_return(status: 429, headers: { 'Retry-After' => '300' })
    worker = RetryVersionDependenciesWorker
    worker.clear
    Sidekiq::Testing.server_middleware { |chain| chain.add RegistryDeferral }
    jid = worker.perform_async(@registry.id, version.id)
    worker.jobs.sole['retry_count'] = 3
    Appsignal.stubs(:increment_counter).with { |name, *| %w[registry_cooldown_checks registry_jobs_deferred].exclude?(name) }
    Appsignal.expects(:increment_counter).with('registry_cooldown_checks', 1, host: 'artifacthub.io', result: 'clear')
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_cooldown_seconds' }
    Appsignal.expects(:increment_counter).with('registry_cooldown_checks', 1, host: 'artifacthub.io', result: 'blocked')
    Appsignal.expects(:increment_counter).with('registry_jobs_deferred', 1, ecosystem: 'helm')
    Appsignal.expects(:add_distribution_value).with('registry_cooldown_seconds', anything, host: 'artifacthub.io')
    REDIS.set(Ecosystem::Helm::API_COOLDOWN, 1, ex: 120)
    started = Time.now.to_f

    worker.perform_one
    assert_not_requested :get, url
    job = worker.jobs.sole
    assert_equal jid, job['jid']
    assert_equal 3, job['retry_count']
    assert_operator job.fetch('at'), :>=, started + 119

    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
    error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform_one }
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    assert_includes ignored, error.class.name
    assert_not_includes ignored, Ecosystem::Base::DependenciesUnavailable.name
    assert_in_delta 300, error.retry_after, 2
    assert_requested :get, url, times: 1
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove RegistryDeferral }
    RetryVersionDependenciesWorker.clear
    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
  end

  test 'a successful empty chart lookup survives later syncs and queued retries' do
    @registry.save!
    package = @registry.packages.create!(name: 'foo/bar', ecosystem: 'helm')
    old = package.versions.create!(number: '1.0.0', registry_id: @registry.id, metadata: { 'content_url' => 'https://example.org/chart.tgz' })
    url = 'https://artifacthub.io/api/v1/packages/helm/foo/bar'
    stub_request(:get, url).to_return(body: {
      name: 'bar', repository: { name: 'foo' }, available_versions: [{ version: '2.0.0' }, { version: '1.0.0' }]
    }.to_json)
    old_request = stub_request(:get, "#{url}/1.0.0").to_return(body: { version: '1.0.0', data: { apiVersion: 'v2' } }.to_json)
    new_request = stub_request(:get, "#{url}/2.0.0").to_return(body: { version: '2.0.0', data: { apiVersion: 'v2', dependencies: [] } }.to_json)

    SyncPackageWorker.new.perform(@registry.id, package.name, true)
    assert_equal 2, package.versions.count
    package.versions.each { |version| RetryVersionDependenciesWorker.new.perform(@registry.id, version.id) }
    @registry.reload.import_version_dependencies(package, package.name, package.versions.reload, {})

    assert_requested old_request, times: 1
    assert_requested new_request, times: 1
    assert_equal 'https://example.org/chart.tgz', old.reload.download_url
  end

  test 'a dependency retry can recover after an invalid or failed chart lookup' do
    @registry.save!
    package = @registry.packages.create!(name: 'foo/bar', ecosystem: 'helm')
    version = package.versions.create!(number: '1.0.0', registry_id: @registry.id)
    empty = { version: '1.0.0', data: { apiVersion: 'v2' } }
    stub_request(:get, 'https://artifacthub.io/api/v1/packages/helm/foo/bar/1.0.0')
      .to_raise(URI::InvalidURIError)
      .then.to_return(status: 503, body: empty.to_json)
      .then.to_return(body: '{}')
      .then.to_return(body: empty.merge(version: '9.0.0').to_json)
      .then.to_return(body: { version: '1.0.0', data: { apiVersion: 'v2', dependencies: nil } }.to_json)
      .then.to_return(body: { data: { dependencies: [{ name: 'redis', version: '7.x' }] } }.to_json)

    6.times { RetryVersionDependenciesWorker.new.perform(@registry.id, version.id) }
    assert_equal [['redis', '7.x']], version.dependencies.pluck(:package_name, :requirements)
  end

  test 'rate limited dependencies on an older release retry independently' do
    @registry.save!
    package = @registry.packages.create!(name: 'foo/bar', ecosystem: 'helm')
    old = package.versions.create!(number: '1.0.0', registry_id: @registry.id)
    url = 'https://artifacthub.io/api/v1/packages/helm/foo/bar'
    stub_request(:get, "#{url}/1.0.0").to_return(status: 429, headers: { 'Retry-After' => '300' })
      .then.to_return(body: { data: { dependencies: [{ name: 'redis', version: '7.x' }] } }.to_json)
    RetryVersionDependenciesWorker.expects(:perform_in).with { |delay, registry_id, id| delay >= 300 && registry_id == @registry.id && id == old.id }

    @registry.import_version_dependencies(package, package.name, package.versions, {})
    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
    RetryVersionDependenciesWorker.new.perform(@registry.id, old.id)
    assert_equal [['redis', '7.x']], old.dependencies.pluck(:package_name, :requirements)
  ensure
    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
  end

  test 'a throttled Helm catalog does not interrupt other registries' do
    @registry.save!
    stub_request(:get, 'https://artifacthub.io/api/v1/helm-exporter').to_return(status: 429)
    other = mock
    other.expects(:sync_all_packages_async)
    scope = stub
    scope.stubs(:find_each).multiple_yields([@registry], [other])
    Registry.stubs(:frequently_synced).returns(scope)

    Registry.sync_all_packages_async
  ensure
    REDIS.del(Ecosystem::Helm::API_COOLDOWN)
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://artifacthub.io/packages/helm/prometheus-community/kube-prometheus-stack'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://artifacthub.io/packages/helm/prometheus-community/kube-prometheus-stack/74.0.0'
  end

  test 'registry_url with invalid name format' do
    @package.name = 'invalid-name'
    assert_nil @ecosystem.registry_url(@package)
  end

  test 'download_url' do
    @version.metadata = { 'content_url' => 'https://example.com/charts/kube-prometheus-stack-74.0.0.tgz' }
    assert_equal 'https://example.com/charts/kube-prometheus-stack-74.0.0.tgz', @ecosystem.download_url(@package, @version)
  end

  test 'download_url without version returns nil' do
    assert_nil @ecosystem.download_url(@package)
  end

  test 'download_url returns nil when content_url missing' do
    @version.metadata = {}
    assert_nil @ecosystem.download_url(@package, @version)
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, 'https://artifacthub.io/packages/helm/prometheus-community/kube-prometheus-stack'
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm install kube-prometheus-stack prometheus-community/kube-prometheus-stack'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm install kube-prometheus-stack prometheus-community/kube-prometheus-stack --version 74.0.0'
  end

  test 'install_command without repo url' do
    @package.metadata = {}
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'helm install kube-prometheus-stack prometheus-community/kube-prometheus-stack'
  end

  test 'install_command with invalid name format' do
    @package.name = 'invalid-name'
    install_command = @ecosystem.install_command(@package)
    assert_nil install_command
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, 'https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack'
  end

  test 'check_status_url with invalid name format' do
    @package.name = 'invalid-name'
    check_status_url = @ecosystem.check_status_url(@package)
    assert_nil check_status_url
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:helm/prometheus-community/kube-prometheus-stack'
    assert Purl::PackageURL.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:helm/prometheus-community/kube-prometheus-stack@74.0.0'
    assert Purl::PackageURL.parse(purl)
  end

  test 'purl with invalid name format' do
    @package.name = 'invalid-name'
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:helm/invalid-name'
  end

  test 'purl_type' do
    assert_equal @ecosystem.class.purl_type, 'helm'
  end

  test 'all_package_names' do
    stub_request(:get, "https://artifacthub.io/api/v1/helm-exporter")
      .to_return({ status: 200, body: file_fixture('helm/helm-exporter') })

    all_package_names = @ecosystem.all_package_names
    assert_kind_of Array, all_package_names
    assert all_package_names.any?
    all_package_names.each do |name|
      assert_match /\w+\/\w+/, name
    end
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/search?kind=0&sort=last_updated&limit=60")
      .to_return({ status: 200, body: file_fixture('helm/search-results') })

    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_kind_of Array, recently_updated_package_names
    assert recently_updated_package_names.any?
  end

  test 'package_metadata' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack")
      .to_return({ status: 200, body: file_fixture('helm/prometheus-community-kube-prometheus-stack') })

    package_metadata = @ecosystem.package_metadata('prometheus-community/kube-prometheus-stack')

    assert_equal package_metadata[:name], "prometheus-community/kube-prometheus-stack"
    assert package_metadata[:description].present?
    assert_equal package_metadata[:namespace], "prometheus-community"
    assert_kind_of Array, package_metadata[:keywords_array]
    assert_equal package_metadata[:downloads], 0
    assert_equal package_metadata[:downloads_period], "total"
    assert package_metadata[:metadata]['app_version'].present?
    assert package_metadata[:metadata]['chart_version'].present?
    assert package_metadata[:metadata]['repository_url'].present?
  end

  test 'package_metadata with invalid name format' do
    package_metadata = @ecosystem.package_metadata('invalid-name')
    assert_equal package_metadata, false
  end

  test 'versions_metadata' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack")
      .to_return({ status: 200, body: file_fixture('helm/prometheus-community-kube-prometheus-stack') })

    package_metadata = @ecosystem.package_metadata('prometheus-community/kube-prometheus-stack')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_kind_of Array, versions_metadata

    if versions_metadata.any?
      first_version = versions_metadata.first
      assert first_version[:number].present?
      assert_equal first_version[:licenses], package_metadata[:licenses]
      assert_kind_of Hash, first_version[:metadata]
      assert_equal 'https://charts.example.com/chart.tgz', first_version[:metadata]['content_url']
    end
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack/74.0.0")
      .to_return({ status: 200, body: file_fixture('helm/prometheus-community-kube-prometheus-stack-74.0.0') })

    deps = @ecosystem.dependencies_metadata('prometheus-community/kube-prometheus-stack', '74.0.0', {})

    assert_kind_of Array, deps
    assert deps.any?

    named_dep = deps.find { |d| d[:package_name] == 'prometheus-community/kube-state-metrics' }
    assert named_dep
    assert_equal 'runtime', named_dep[:kind]
    assert_equal 'helm', named_dep[:ecosystem]
    assert named_dep[:requirements].present?

    # Deps without artifacthub_repository_name use just the name
    crds_dep = deps.find { |d| d[:package_name] == 'crds' }
    assert crds_dep
  end

  test 'dependencies_metadata with invalid name format' do
    deps = @ecosystem.dependencies_metadata('invalid-name', '1.0.0', {})
    assert_equal [], deps
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack")
      .to_return({ status: 200, body: file_fixture('helm/prometheus-community-kube-prometheus-stack') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('prometheus-community/kube-prometheus-stack')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The API should only have been called once (for the initial fetch)
    assert_requested(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack", times: 1)
  end

  test 'check_status with valid package' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack")
      .to_return({ status: 200 })

    status = @ecosystem.check_status(@package)
    assert_nil status
  end

  test 'check_status with removed package' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/prometheus-community/kube-prometheus-stack")
      .to_return({ status: 404 })

    status = @ecosystem.check_status(@package)
    assert_equal "removed", status
  end

  test 'check_status with invalid name format' do
    @package.name = 'invalid-name'
    status = @ecosystem.check_status(@package)
    assert_nil status
  end

  test 'versions_metadata and dependencies_metadata share one per-version fetch' do
    version_stub = stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/foo/bar/1.0.0")
      .to_return(status: 200, body: '{"content_url":"https://example.com/x.tgz","data":{"dependencies":[{"name":"dep","version":"1"}]}}',
                 headers: { 'Content-Type' => 'application/json' })

    pkg = { name: 'foo/bar', versions: [{ 'version' => '1.0.0', 'ts' => 0 }], licenses: 'MIT' }
    versions = @ecosystem.versions_metadata(pkg)
    assert_equal 'https://example.com/x.tgz', versions.first[:metadata]['content_url']

    deps = @ecosystem.dependencies_metadata('foo/bar', '1.0.0', nil)
    assert_equal 'dep', deps.first[:package_name]

    assert_requested version_stub, times: 1
  end

  test 'fetch_version_details caches nil on error and does not refetch' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/foo/bar/1.0.0")
      .to_return(status: 500, body: 'not json')

    assert_nil @ecosystem.fetch_version_details('foo', 'bar', '1.0.0')
    assert_nil @ecosystem.fetch_version_details('foo', 'bar', '1.0.0')
    assert_equal [], @ecosystem.dependencies_metadata('foo/bar', '1.0.0', nil)
    assert_requested :get, "https://artifacthub.io/api/v1/packages/helm/foo/bar/1.0.0", times: 1
  end

  test 'versions_metadata caps at NEW_VERSIONS_PER_SYNC newest versions' do
    versions = (1..8).map { |i| { 'version' => "1.#{i}.0", 'ts' => 1_700_000_000 + i } }
    pkg = { name: 'foo/bar', versions: versions, licenses: 'MIT' }
    result = @ecosystem.versions_metadata(pkg)
    assert_equal Ecosystem::Helm::NEW_VERSIONS_PER_SYNC, result.length
    assert_equal ['1.8.0', '1.7.0', '1.6.0', '1.5.0', '1.4.0'], result.map { |v| v[:number] }
  end

  test 'versions_metadata applies the cap after excluding existing versions' do
    versions = (1..8).map { |i| { 'version' => "1.#{i}.0", 'ts' => 1_700_000_000 + i } }
    pkg = { name: 'foo/bar', versions: versions, licenses: 'MIT' }
    result = @ecosystem.versions_metadata(pkg, ['1.8.0', '1.7.0', '1.6.0', '1.5.0', '1.4.0'])
    assert_equal ['1.3.0', '1.2.0', '1.1.0'], result.map { |v| v[:number] }
  end

  test 'missing details for five listed releases do not block older releases or mark dependencies empty' do
    @registry.save!
    url = 'https://artifacthub.io/api/v1/packages/helm/foo/bar'
    versions = (1..6).map { |i| { version: "#{i}.0.0", ts: 1_700_000_000 + i } }
    stub_request(:get, url).to_return(body: { name: 'bar', repository: { name: 'foo' }, available_versions: versions }.to_json)
    stub_request(:get, %r{#{url}/[2-5]\.0\.0$}).to_return(status: 404, body: '{"message":""}')
    stub_request(:get, "#{url}/6.0.0").to_return(status: 410)
    stub_request(:get, "#{url}/1.0.0").to_return(body: '{"content_url":"https://example.org/old.tgz"}')

    SyncPackageWorker.new.perform(@registry.id, 'foo/bar', true)
    package = @registry.packages.find_by!(name: 'foo/bar')
    assert_equal 5, package.versions.count
    assert_not package.versions.exists?(number: '1.0.0')
    package.versions.each do |release|
      assert_nil release.download_url
      assert_not release.metadata.key?('has_dependencies')
    end

    SyncPackageWorker.new.perform(@registry.id, 'foo/bar', true)
    assert_equal 'https://example.org/old.tgz', package.versions.find_by!(number: '1.0.0').download_url
    assert_equal 6, package.versions.count
  end

  test 'versions_metadata drops versions whose per-version fetch failed' do
    stub_request(:get, "https://artifacthub.io/api/v1/packages/helm/foo/bar/2.0.0")
      .to_return(status: 503, body: '')
    pkg = { name: 'foo/bar', versions: [{ 'version' => '1.0.0', 'ts' => 100 }, { 'version' => '2.0.0', 'ts' => 200 }], licenses: 'MIT' }
    result = @ecosystem.versions_metadata(pkg)
    assert_equal ['1.0.0'], result.map { |v| v[:number] }
  end
end
