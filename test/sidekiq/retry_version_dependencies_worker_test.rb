require "test_helper"

class RetryVersionDependenciesWorkerTest < ActiveSupport::TestCase
  setup { RetryVersionDependenciesWorker.clear }
  teardown { RetryVersionDependenciesWorker.clear }

  test 'PyPI retries recover matching wheel requirements once per metadata digest' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'some_package', ecosystem: 'pypi')
    version = package.versions.create!(number: '1.0')
    headers = "Name: Some-Package\r\nVersion: 1.0\r\nRequires-Dist: pillow (>=6.2.0)\r\nRequires-Dist: typing;\r\n python_version < '3.5'\r\n"
    bodies = [headers, headers, "#{headers}Summary: Linux build\r\n\r\nRequires-Dist: ignored"]
    urls = stub_wheels(bodies)
    stub_request(:get, "#{urls.first}.metadata").to_return(body: headers)
    stub_request(:get, "#{urls.last}.metadata").to_return(body: bodies.last)

    2.times { RetryVersionDependenciesWorker.new.perform(registry.id, version.id) }
    assert_equal [['pillow', '>=6.2.0', 'runtime'], ['typing', '*', "python_version < '3.5'"]],
                 version.reload.dependencies.order(:package_name).pluck(:package_name, :requirements, :kind)
    assert_requested :get, "#{urls.first}.metadata", times: 1
    assert_not_requested :get, "#{urls.second}.metadata"
  end

  test 'PyPI skips conflicting, unavailable or mismatched wheel metadata' do
    importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
    body = "Name: some_package\nVersion: 1.0\nRequires-Dist: python-dateutil"
    other = "#{body} (>=2)"
    urls = stub_wheels([body, other])
    stub_request(:get, "#{urls.first}.metadata").to_return(body: body)
    stub_request(:get, "#{urls.last}.metadata").to_return({ body: other }, { status: 404 }, { body: body })
    2.times { assert_empty importer.dependencies_metadata('some_package', '1.0', nil) }
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('some_package', '1.0', nil) }
    assert_requested :get, 'https://pypi.org/simple/some-package/', times: 1
  end

  test 'PyPI respects Retry-After on wheel lookups' do
    importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
    url = stub_wheels(['metadata']).first
    stub_request(:get, "#{url}.metadata").to_return(status: 429, headers: { 'Retry-After' => '900' })
    2.times do
      error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('some_package', '1.0', nil) }
      assert_operator error.retry_after, :>=, 898
    end
    assert_requested :get, "#{url}.metadata", times: 1
  end

  def stub_wheels(bodies)
    urls = bodies.each_index.map { |i| "https://files.pythonhosted.org/packages/aa/bb/some_package-1.0-cp3#{i}-none-any.whl" }
    files = urls.map { |url| { url: url, packagetype: 'bdist_wheel' } }
    index = urls.zip(bodies).map { |url, body| { url: url, 'core-metadata' => { sha256: Digest::SHA256.hexdigest(body) } } }
    stub_request(:get, 'https://pypi.org/pypi/some_package/1.0/json').to_return(body: { info: { requires_dist: nil }, urls: files }.to_json)
    stub_request(:get, 'https://pypi.org/simple/some-package/').with(headers: { 'Accept' => 'application/vnd.pypi.simple.v1+json' })
      .to_return(body: { files: index }.to_json)
    urls
  end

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

  test 'RubyGems retries skip deleted releases and unrelated registries' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    package = registry.packages.create!(name: 'nokogiri', ecosystem: 'rubygems')
    version = package.versions.create!(number: '0.3.0')
    url = 'https://rubygems.org/api/v2/rubygems/nokogiri/versions/0.3.0.json'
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
