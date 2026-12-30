require "test_helper"

class RetryVersionDependenciesWorkerTest < ActiveSupport::TestCase
  setup { RetryVersionDependenciesWorker.clear }
  teardown { RetryVersionDependenciesWorker.clear }

  test 'a failed Cargo dependency request retries only that release and preserves sibling imports' do
    Ecosystem::Cargo.any_instance.stubs(:sleep)
    registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    url = 'https://crates.io/api/v1/crates/parameters_lib'
    stub_request(:get, "#{url}?include=keywords,categories").to_return(body: file_fixture('cargo/parameters_lib'))
    stub_request(:get, "#{url}/versions?per_page=100&sort=date").to_return(body: file_fixture('cargo/parameters_lib_versions'))
    stub_request(:get, "#{url}/0.2.2/dependencies").to_return(body: file_fixture('cargo/dependencies'))
    stub_request(:get, "#{url}/0.1.0-dev.1/dependencies").to_return(body: '{"dependencies":[]}')
    stub_request(:get, "#{url}/0.1.0-dev.2/dependencies").to_return(status: 404)
    stub_request(:get, "#{url}/0.1.0/dependencies").to_return(
      { status: 503, body: '{"errors":[{"detail":"Service unavailable"}]}' },
      { status: 429, headers: { 'Retry-After' => 15.minutes.from_now.httpdate } },
      { body: file_fixture('cargo/dependencies') }
    )

    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)
    package = registry.packages.find_by!(name: 'parameters_lib')
    version = package.versions.find_by!(number: '0.1.0')
    assert_empty version.dependencies
    assert_equal ['regex'], package.versions.find_by!(number: '0.2.2').dependencies.pluck(:package_name)
    assert_equal [[registry.id, version.id]], RetryVersionDependenciesWorker.jobs.pluck('args')

    worker = RetryVersionDependenciesWorker.new
    error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    backoff = RetryVersionDependenciesWorker.sidekiq_retry_in_block
    assert_operator backoff.call(0, error), :>=, 898
    assert_operator backoff.call(4, error), :>=, 2.hours.to_i
    2.times { worker.perform(registry.id, version.id) }
    assert_equal [['regex', '^1.5.0']], version.reload.dependencies.pluck(:package_name, :requirements)
    assert_requested :get, "#{url}/0.1.0/dependencies", times: 3
    assert_requested :get, "#{url}/versions?per_page=100&sort=date", times: 1
  end

  test 'PyPI pauses the import after rate limiting and defers both dependency fetches' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    release = [{ upload_time: '2026-01-01', digests: { sha256: 'abc' } }]
    metadata = { info: { name: 'client' }, releases: { '1.0' => release, '2.0' => release } }
    stub_request(:get, 'https://pypi.org/pypi/client/json').to_return(body: metadata.to_json)
    stub_request(:get, 'https://pypistats.org/api/packages/client/recent').to_return(body: '{}')
    versions = %r{https://pypi.org/pypi/client/[^/]+/json}
    stub_request(:get, versions).to_return(status: 429, headers: { 'Retry-After' => '900' })
    earliest = 15.minutes.from_now.to_f
    SyncPackageWorker.new.perform(registry.id, 'client', true)

    assert_requested :get, versions, times: 1
    jobs = RetryVersionDependenciesWorker.jobs
    assert_equal registry.packages.sole.versions.ids.sort, jobs.map { |job| job['args'].last }.sort
    assert_equal 2, jobs.length
    jobs.each { |job| assert_operator job['at'], :>=, earliest }
  end

  test 'PyPI shares failed lookups but retries only transient errors' do
    registry = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi')
    importer = registry.ecosystem_instance
    url = 'https://pypi.org/pypi/client/1.0/json'
    stub_request(:get, url).to_return({ status: 503 }, { status: 404 })
    assert_nil importer.version_licenses('client', '1.0')
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('client', '1.0', nil) }
    importer.clear_version_cache
    assert_nil importer.version_licenses('client', '1.0')
    assert_empty importer.dependencies_metadata('client', '1.0', nil)
    assert_requested :get, url, times: 2
    assert_nil importer.version_licenses('client', "bad\x00version")
  end

  test 'PyPI retries link extras to the base package' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    target = registry.packages.create!(name: 'requests', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'client', ecosystem: 'pypi')
    version = package.versions.create!(number: '1.0')
    stub_request(:get, 'https://pypi.org/pypi/client/1.0/json').to_return(
      { body: '{"message":"Unavailable"}' },
      { body: '{"info":{"requires_dist":["requests[socks]>=2"]}}' }
    )
    worker = RetryVersionDependenciesWorker.new
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    worker.perform(registry.id, version.id)
    assert_equal target.id, version.dependencies.sole.package_id
  end

  test 'RubyGems sync and retry keep native dependencies separate from the ruby build' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    root = 'https://rubygems.org/api'
    stub_request(:get, "#{root}/v1/gems/nokogiri.json").to_return(body: { name: 'nokogiri' }.to_json)
    platform = 'x86_64-linux-musl'
    builds = ['ruby', platform].map { |p| { number: '1.20.0', platform: p, sha: 'abc', created_at: '2026-12-26' } }
    stub_request(:get, "#{root}/v1/versions/nokogiri.json").to_return(body: builds.to_json)
    url = "#{root}/v2/rubygems/nokogiri/versions/1.20.0.json"
    response = lambda do |p, dep|
      { platform: p, dependencies: { development: [], runtime: [{ name: dep, requirements: '>= 0' }] } }.to_json
    end
    ruby = response.call('ruby', 'mini_portile2')
    stub_request(:get, "#{url}?platform=ruby").to_return(body: ruby)
    stub_request(:get, "#{url}?platform=#{platform}").to_return({ body: ruby }, { body: response.call(platform, 'racc') })

    SyncPackageWorker.new.perform(registry.id, 'nokogiri', true)
    versions = registry.packages.sole.versions
    assert_equal 'mini_portile2', versions.find_by!(number: '1.20.0').dependencies.sole.package_name
    native = versions.find_by!(number: "1.20.0-#{platform}")
    assert_empty native.dependencies
    assert_equal [registry.id, native.id], RetryVersionDependenciesWorker.jobs.sole['args']
    RetryVersionDependenciesWorker.new.perform(registry.id, native.id)
    assert_equal 'racc', native.reload.dependencies.sole.package_name
  end

  test 'RubyGems retries use the ruby build when gem metadata overwrote the platform' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    package = registry.packages.create!(name: 'rubystats', ecosystem: 'rubygems')
    version = package.versions.create!(number: '0.3.0', metadata: { platform: 'bogus' })
    stub_request(:get, 'https://rubygems.org/api/v2/rubygems/rubystats/versions/0.3.0.json?platform=ruby')
      .to_return(body: file_fixture('rubygems/0.3.0.json'))

    RetryVersionDependenciesWorker.new.perform(registry.id, version.id)
    assert_equal %w[hoe minitest], version.reload.dependencies.order(:package_name).pluck(:package_name)
  end

  test 'RubyGems retries skip deleted releases and unrelated registries' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    package = registry.packages.create!(name: 'nokogiri', ecosystem: 'rubygems')
    version = package.versions.create!(number: '0.3.0')
    url = 'https://rubygems.org/api/v2/rubygems/nokogiri/versions/0.3.0.json?platform=ruby'
    stub_request(:get, url).to_return({ status: 503 }, { body: file_fixture('rubygems/0.3.0.json') })
    worker = RetryVersionDependenciesWorker.new
    worker.perform(registry.id + 1, version.id)
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    worker.perform(registry.id, version.id)
    assert_equal %w[hoe minitest], version.dependencies.order(:package_name).pluck(:package_name)
    version.destroy!
    worker.perform(registry.id, version.id)
    assert_requested :get, url, times: 2
  end
end
