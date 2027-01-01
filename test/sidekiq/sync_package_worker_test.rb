require "test_helper"

class SyncPackageWorkerTest < ActiveSupport::TestCase
  test 'fresh npm and Go packages defer before fetching metadata' do
    [['npm', 'registry.npmjs.org', 'base62'], ['go', 'proxy.golang.org', 'github.com/pkg/errors']].each do |eco, host, name|
      registry = Registry.create!(name: host, url: "https://#{host}", ecosystem: eco)
      package = registry.packages.create!(name: name, ecosystem: eco, last_synced_at: 1.hour.ago)
      SyncPackageWorker.expects(:perform_at).with(package.reload.next_sync_at, registry.id, name)
      SyncPackageWorker.new.perform(registry.id, name)
    end
    assert_not_requested :get, %r{https://}
  end

  test 'unavailable metrics do not prevent a successful sync or mask a registry failure' do
    Appsignal.stubs(:increment_counter).raises(RuntimeError, 'metrics unavailable')
    Appsignal.stubs(:add_distribution_value).raises(RuntimeError, 'metrics unavailable')
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    stub_request(:get, 'https://registry.npmjs.org/base62')
      .to_return(body: file_fixture('npm/base62')).then.to_return(status: 429, headers: { 'Retry-After' => '120' })

    worker = SyncPackageWorker.new
    worker.perform(registry.id, 'base62', true)
    assert registry.packages.find_by!(name: 'base62').versions.exists?
    error = assert_raises(Ecosystem::Npm::RateLimited) { worker.perform(registry.id, 'base62', true) }
    assert_in_delta 120, error.delay, 2
  ensure
    REDIS.del(Ecosystem::Npm::Cooldown.key('registry.npmjs.org'))
  end

  test 'forced npm updates still reach the registry during cooldown' do
    freeze_time
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_sync_interval_seconds' }
    Appsignal.expects(:add_distribution_value).with('registry_sync_interval_seconds', 3600,
                                                   ecosystem: 'npm', source: 'by_name', tier: 'regular')
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'base62', ecosystem: 'npm', last_synced_at: 1.hour.ago)
    stub_request(:get, 'https://registry.npmjs.org/base62').to_return(body: file_fixture('npm/base62'))
    SyncPackageWorker.new.perform(registry.id, package.name, true)
    assert package.reload.versions.exists?
  end

  test 'Cargo distinguishes missing crates from failed metadata requests on forced sync' do
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'ws_stream_tungstenite', ecosystem: 'cargo', last_synced_at: 1.day.ago)
    last_sync = package.reload.last_synced_at
    url = "https://crates.io/api/v1/crates/#{package.name}?include=keywords,categories"
    error = { errors: [{ detail: 'request failed' }] }.to_json
    sync = -> { SyncPackageWorker.new.perform(registry.id, package.name, true) }

    stub_request(:get, url).to_return(status: 503, body: error)
    assert_raises(Ecosystem::Cargo::VersionsUnavailable, &sync)
    stub_request(:get, url).to_return(status: 200, body: error)
    assert_raises(Ecosystem::Cargo::VersionsUnavailable, &sync)
    stub_request(:get, url).to_return(status: 200, body: { crate: { id: '' } }.to_json)
    assert_raises(Ecosystem::Cargo::VersionsUnavailable, &sync)
    [400, 404, 410].each do |status|
      stub_request(:get, url).to_return(status: status, body: error)
      assert_equal false, sync.call
    end
    assert_equal last_sync, package.reload.last_synced_at
  end

  test 'Cargo records inconclusive status checks but retries imports' do
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'rand', ecosystem: 'cargo', status: 'deprecated', last_synced_at: 3.days.ago)
    last_sync = package.reload.last_synced_at
    url = 'https://crates.io/api/v1/crates/rand?include=keywords,categories'

    { 503 => Ecosystem::Cargo::VersionsUnavailable, 200 => Oj::ParseError }.each do |status, error|
      stub_request(:get, url).to_return(status: status, body: '<html>')
      assert_changes -> { package.reload.last_status_checked_at } do
        CheckPackageStatusWorker.new.perform(registry.id, package.id)
      end
      assert_equal 'deprecated', package[:status]
      assert_raises(error) { SyncPackageByIdWorker.new.perform(registry.id, package.id) }
      assert_equal last_sync, package.reload.last_synced_at
    end
  end

  test 'Cargo retries a rate-limited status check without recording a check' do
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'rand', ecosystem: 'cargo', status: 'deprecated')
    stub_request(:get, 'https://crates.io/api/v1/crates/rand?include=keywords,categories').to_return(status: 429)
    assert_raises(Ecosystem::Cargo::RateLimited) { CheckPackageStatusWorker.new.perform(registry.id, package.id) }
    assert_nil package.reload.last_status_checked_at
    assert_equal 'deprecated', package[:status]
  ensure
    REDIS.del(Ecosystem::Cargo::API_COOLDOWN)
  end

  test 'Cargo maintainer requests share HTTP-date backoff with status workers' do
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'rand', ecosystem: 'cargo')
    stub_request(:get, 'https://crates.io/api/v1/crates/rand/owner_user')
      .to_return(status: 429, headers: { 'Retry-After' => 10.minutes.from_now.httpdate })
    assert_raises(Ecosystem::Cargo::RateLimited) { SyncMaintainersWorker.new.perform(package.id) }
    error = assert_raises(Ecosystem::Cargo::RateLimited) { CheckPackageStatusWorker.new.perform(registry.id, package.id) }
    assert_in_delta 600, error.delay, 2
    assert_nil package.reload.last_status_checked_at
  ensure
    REDIS.del(Ecosystem::Cargo::API_COOLDOWN)
  end

  test 'Cargo sync restores an available crate with one metadata request' do
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'parameters_lib', ecosystem: 'cargo', status: 'removed')
    url = "https://crates.io/api/v1/crates/#{package.name}"
    metadata = stub_request(:get, "#{url}?include=keywords,categories").to_return(body: file_fixture('cargo/parameters_lib'))
    stub_request(:get, "#{url}/versions?per_page=100&sort=date").to_return(body: file_fixture('cargo/parameters_lib_versions'))
    stub_request(:get, 'https://index.crates.io/pa/ra/parameters_lib').to_return(status: 404)
    Ecosystem::Cargo.any_instance.stubs(:sleep)

    SyncPackageWorker.new.perform(registry.id, package.name, true)

    assert_requested metadata, times: 1
    assert_equal 'active', package.reload[:status]
    assert package.last_status_checked_at
    assert_equal 4, package.versions.count
  end

  test 'Cargo shares API backoff across workers and polling without blocking the sparse index' do
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_sync_duration_ms' }
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
                                                   { ecosystem: 'cargo', source: 'by_name', outcome: 'rate_limited' })
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
                                                   { ecosystem: 'cargo', source: 'by_id', outcome: 'deferred' })
    registry = Registry.create!(name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    package = registry.packages.create!(name: 'rand', ecosystem: 'cargo', last_synced_at: 3.days.ago)
    limited = stub_request(:get, 'https://crates.io/api/v1/crates/serde?include=keywords,categories')
      .to_return(status: 429, headers: { 'Retry-After' => '900' })
    error = assert_raises(Ecosystem::Cargo::RateLimited) { SyncPackageWorker.new.perform(registry.id, 'serde', true) }
    assert_in_delta 900, error.delay, 1
    assert_operator SyncPackageWorker.sidekiq_retry_in_block.call(0, error), :>=, error.delay
    assert_operator SyncPackageWorker.sidekiq_retry_in_block.call(10, error), :>=, 10_015
    assert_raises(Ecosystem::Cargo::RateLimited) { SyncPackageByIdWorker.new.perform(registry.id, package.id) }
    assert_raises(Ecosystem::Cargo::RateLimited) { SyncMaintainersWorker.new.perform(package.id) }
    assert_raises(Ecosystem::Cargo::RateLimited) { registry.ecosystem_instance.recent_changes_since(15.minutes.ago) }
    assert_requested limited, times: 1

    stub_request(:get, 'https://index.crates.io/ra/nd/rand').to_return(body: { name: 'rand', vers: '0.8.5', deps: [] }.to_json)
    assert_equal [], registry.ecosystem_instance.dependencies_metadata('rand', '0.8.5', {})
  ensure
    REDIS.del(Ecosystem::Cargo::API_COOLDOWN)
  end

  test 'a package created by another sync between lookup and insert raises an ignored error and syncs on retry' do
    registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    stub_request(:get, 'https://rubygems.org/api/v1/gems/graphql-client.json')
      .to_return(status: 200, body: { name: 'graphql-client', licenses: ['MIT'] }.to_json)
    stub_request(:get, 'https://rubygems.org/api/v1/versions/graphql-client.json').to_return(status: 200, body: '[]')
    other_sync = lambda do |package|
      Package.insert_all!([package.attributes.slice('registry_id', 'name', 'ecosystem').merge(created_at: Time.current, updated_at: Time.current)])
    end

    Package.set_callback(:create, :before, other_sync)
    begin
      error = assert_raises(Registry::ConcurrentPackageSync) { SyncPackageWorker.new.perform(registry.id, 'graphql-client') }
    ensure
      Package.skip_callback(:create, :before, other_sync)
    end
    assert_includes YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors'), error.class.name

    # the failed save rolled the callback's row back with it
    competing = registry.packages.create!(name: 'graphql-client', ecosystem: 'rubygems')

    SyncPackageWorker.new.perform(registry.id, 'graphql-client')
    assert_equal [[competing.id, 'MIT']], registry.packages.pluck(:id, :licenses)
  end

  test 'a package committed by another sync before validation raises the same ignored error' do
    registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    stub_request(:get, 'https://rubygems.org/api/v1/gems/graphql-client.json')
      .to_return(status: 200, body: { name: 'graphql-client', licenses: ['MIT'] }.to_json)
    other_sync = lambda do |package|
      Package.insert_all!([package.attributes.slice('registry_id', 'name', 'ecosystem').merge(created_at: Time.current, updated_at: Time.current)])
    end

    Package.set_callback(:validation, :before, other_sync)
    begin
      assert_raises(Registry::ConcurrentPackageSync) { SyncPackageWorker.new.perform(registry.id, 'graphql-client') }
    ensure
      Package.skip_callback(:validation, :before, other_sync)
    end
  end

  test 'an invalid new package still raises the validation error' do
    registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    stub_request(:get, 'https://rubygems.org/api/v1/gems/graphql-client.json')
      .to_return(status: 200, body: { name: 'graphql-client' }.to_json)
    Package.any_instance.stubs(:save!).raises(ActiveRecord::RecordInvalid.new(Package.new))

    assert_raises(ActiveRecord::RecordInvalid) { SyncPackageWorker.new.perform(registry.id, 'graphql-client') }
  end

  {
    'empty error response' => { status: 402, body: '' },
    'null response' => { status: 200, body: 'null' },
    'missing distribution' => { status: 404, body: '{"message":"Not found","code":404}' }
  }.each do |description, response|
    test "CPAN sync returns false for #{description}" do
      registry = Registry.create!(name: 'cpan.org', url: 'https://cpan.org', ecosystem: 'cpan')
      name = 'JavaScript::Minifier::XS'
      url = "https://fastapi.metacpan.org/v1/release/#{name}"
      stub_request(:get, url).to_return(response)

      assert_equal false, SyncPackageWorker.new.perform(registry.id, name)

      assert_empty registry.packages
      assert_requested :get, url, times: 1
    end
  end

  {
    'GitHub' => 'https://github.com/github-community-projects/graphql-client',
    'GitLab' => 'https://gitlab.com/gitlab-community-projects/subgroup/graphql-client',
    'Bitbucket' => 'https://bitbucket.org/bitbucket-org/graphql-client'
  }.each do |host, repository_url|
    test "sync preserves the #{host} repository URL from RubyGems metadata" do
      registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
      stub_request(:get, 'https://rubygems.org/api/v1/gems/graphql-client.json')
        .to_return(status: 200, body: {
          name: 'graphql-client', homepage_uri: repository_url, source_code_uri: nil, licenses: ['MIT']
        }.to_json)
      stub_request(:get, 'https://rubygems.org/api/v1/versions/graphql-client.json')
        .to_return(status: 200, body: '[]')

      SyncPackageWorker.new.perform(registry.id, 'graphql-client')

      package = registry.packages.find_by!(name: 'graphql-client')
      assert_equal repository_url, package.repository_url
    end
  end

  {
    'github_commenter' => {
      homepage: 'https://github.com/okitan/github_commenter',
      documentation: 'https://rubydoc.info/gems/github_commenter',
      stored: 'https://github.com/rubydoc.info/gems',
      expected: 'https://github.com/okitan/github_commenter'
    },
    'duplicate-homepage' => {
      homepage: 'https://github.com/https://github.com/isovector/type-sets/tree/master/magic-tyfams#readme',
      stored: 'https://github.com/github.com/isovector',
      expected: 'https://github.com/isovector/type-sets'
    }
  }.each do |name, urls|
    test "forced sync repairs the repository URL for #{name}" do
      registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
      package = registry.packages.create!(name: name, ecosystem: 'rubygems', repository_url: urls[:stored], last_synced_at: Time.current)
      stub_request(:get, "https://rubygems.org/api/v1/gems/#{name}.json")
        .to_return(status: 200, body: {
          name: name, homepage_uri: urls[:homepage], documentation_uri: urls[:documentation], licenses: ['MIT']
        }.to_json)
      stub_request(:get, "https://rubygems.org/api/v1/versions/#{name}.json")
        .to_return(status: 200, body: '[]')
      UpdateRepoMetadataWorker.expects(:perform_async).with(package.id)

      SyncPackageWorker.new.perform(registry.id, name, true)

      assert_equal urls[:expected], package.reload.repository_url
    end
  end

  test 'forced CPAN sync preserves the repository URL with repeated hosts in metadata' do
    registry = Registry.create!(name: 'cpan.org', url: 'https://cpan.org', ecosystem: 'cpan')
    name = 'DBIx-Class-FilterColumn-ByType'
    expected = "https://github.com/mattp-/#{name}"
    package = registry.packages.create!(name: name, ecosystem: 'cpan', repository_url: expected, last_synced_at: Time.current)
    stub_request(:get, "https://fastapi.metacpan.org/v1/release/#{name}")
      .to_return(status: 200, body: {
        distribution: name,
        resources: {
          repository: { url: "git://github.com///github.com/mattp-/#{name}.git" },
          homepage: "https://github.com///github.com/mattp-/#{name}/wiki",
          bugtracker: { web: "https://github.com///github.com/mattp-/#{name}/issues" }
        }
      }.to_json)
    stub_request(:get, 'https://fastapi.metacpan.org/v1/release/_search')
      .with(query: { q: "distribution:#{name}", size: '5000' })
      .to_return(status: 200, body: { hits: { hits: [] } }.to_json)

    SyncPackageWorker.new.perform(registry.id, name, true)

    assert_equal expected, package.reload.repository_url
  end

  test 'perform' do
    @registry = Registry.create(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @registry.expects(:sync_package).with('foo', force: false)
    Registry.expects(:find_by_id).with(@registry.id).returns(@registry)
    job = SyncPackageWorker.new
    job.perform(@registry.id, 'foo')
  end

  test 'sync persists the latest published release number for an all-deprecated package' do
    registry = Registry.create!(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    module_path = 'github.com/example/all-deprecated'
    stub_request(:get, "https://pkg.go.dev/v1/module/#{module_path}?licenses=true")
      .to_return(body: { path: module_path, version: 'v2.0.0', repoUrl: 'https://github.com/example/all-deprecated', licenses: [{ types: ['MIT'] }] }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/package/#{module_path}")
      .to_return(body: { modulePath: module_path, version: 'v2.0.0', path: module_path, synopsis: 'Deprecated module' }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/versions/#{module_path}?limit=1000")
      .to_return(body: { items: [
        { modulePath: module_path, version: 'v2.0.0', commitTime: '2025-01-01T00:00:00Z', retracted: false, deprecated: true },
        { modulePath: module_path, version: 'v1.0.0', commitTime: '2024-01-01T00:00:00Z', retracted: false, deprecated: true }
      ] }.to_json)
    %w[v1.0.0 v2.0.0].each do |version|
      stub_request(:get, "https://proxy.golang.org/cached-only/#{module_path}/@v/#{version}.mod")
        .to_return(body: "module #{module_path}\n\ngo 1.24\n")
    end

    SyncPackageWorker.new.perform(registry.id, module_path, true)

    package = registry.packages.find_by!(name: module_path)
    assert_nil package.reload.latest_release_number
    assert_equal 'v2.0.0', package.latest_published_release_number
  end

  test 'sync persists both release numbers for a mixed package whose highest version is deprecated' do
    registry = Registry.create!(name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    module_path = 'github.com/example/mixed'
    stub_request(:get, "https://pkg.go.dev/v1/module/#{module_path}?licenses=true")
      .to_return(body: { path: module_path, version: 'v2.0.0', repoUrl: 'https://github.com/example/mixed', licenses: [{ types: ['MIT'] }] }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/package/#{module_path}")
      .to_return(body: { modulePath: module_path, version: 'v2.0.0', path: module_path, synopsis: 'Mixed module' }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/versions/#{module_path}?limit=1000")
      .to_return(body: { items: [
        { modulePath: module_path, version: 'v2.0.0', commitTime: '2025-01-01T00:00:00Z', retracted: false, deprecated: true },
        { modulePath: module_path, version: 'v1.0.0', commitTime: '2024-01-01T00:00:00Z', retracted: false, deprecated: false }
      ] }.to_json)
    %w[v1.0.0 v2.0.0].each do |version|
      stub_request(:get, "https://proxy.golang.org/cached-only/#{module_path}/@v/#{version}.mod")
        .to_return(body: "module #{module_path}\n\ngo 1.24\n")
    end

    SyncPackageWorker.new.perform(registry.id, module_path, true)

    package = registry.packages.find_by!(name: module_path)
    assert_equal 'v1.0.0', package.reload.latest_release_number
    assert_equal 'v2.0.0', package.latest_published_release_number
  end

  test 'perform force sync' do
    @registry = Registry.create(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @registry.expects(:sync_package).with('foo', force: true)
    Registry.expects(:find_by_id).with(@registry.id).returns(@registry)

    SyncPackageWorker.new.perform(@registry.id, 'foo', true)
  end
end
