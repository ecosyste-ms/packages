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
      { status: 429 }, { body: file_fixture('cargo/dependencies') }
    )

    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)
    package = registry.packages.find_by!(name: 'parameters_lib')
    version = package.versions.find_by!(number: '0.1.0')
    assert_empty version.dependencies
    assert_equal ['regex'], package.versions.find_by!(number: '0.2.2').dependencies.pluck(:package_name)
    assert_equal [[registry.id, version.id]], RetryVersionDependenciesWorker.jobs.pluck('args')

    worker = RetryVersionDependenciesWorker.new
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    2.times { worker.perform(registry.id, version.id) }
    assert_equal [['regex', '^1.5.0']], version.reload.dependencies.pluck(:package_name, :requirements)
    assert_requested :get, "#{url}/0.1.0/dependencies", times: 3
    assert_requested :get, "#{url}/versions?per_page=100&sort=date", times: 1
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
