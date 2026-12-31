require 'test_helper'
require 'rake'
require 'json'

class PackagesRakeTest < ActiveSupport::TestCase
  setup do
    # Only load tasks if they haven't been loaded yet, and suppress stats warning
    if Rake::Task.tasks.empty?
      # Suppress the STATS_DIRECTORIES redefinition warning when loading tasks in tests
      silence_warnings do
        Packages::Application.load_tasks
      end
    end
  end

  test 'upstream ID backfill rejects non-Debian family registries' do
    registry = Registry.create!(name: 'npmjs.org', ecosystem: 'npm', url: 'https://registry.npmjs.org')
    ENV.stubs(:fetch).with('REGISTRY').returns(registry.name)
    error = assert_raises(ArgumentError) { Rake::Task['packages:backfill_upstream_repository_ids'].execute }
    assert_match(/Debian or Ubuntu/, error.message)
  end

  test 'upstream ID backfill copies only valid stored IDs with a URL and skips completed rows' do
    registry = Registry.create!(name: 'debian-13', ecosystem: 'debian', url: 'https://packages.debian.org/trixie')
    metadata = { 'upstream_repository_url' => 'https://github.com/rack/rack', 'upstream_repository_id' => 471102 }
    packages = %w[rack missing invalid completed].index_with do |name|
      registry.packages.create!(name: name, ecosystem: 'debian', repo_metadata: { id: 54336445 })
    end
    packages['rack'].update_columns(metadata: metadata)
    packages['missing'].update_columns(metadata: metadata.except('upstream_repository_url'))
    packages['invalid'].update_columns(metadata: metadata.merge('upstream_repository_id' => 'bad'))
    packages['completed'].update_columns(metadata: metadata, clickhouse_upstream_repository_id: 42)
    ENV.stubs(:fetch).with('REGISTRY').returns('Debian-13')
    task = Rake::Task['packages:backfill_upstream_repository_ids']
    assert_output(/Updated 1 /) { task.execute }
    assert_output(/Updated 0 /) { task.execute }
    assert_equal 471102, packages['rack'].reload.clickhouse_upstream_repository_id
    assert_equal 54336445, packages['rack'].repository_id
    assert_equal metadata, packages['rack'].metadata
    assert_nil packages['missing'].reload.clickhouse_upstream_repository_id
    assert_nil packages['invalid'].reload.clickhouse_upstream_repository_id
    assert_equal 42, packages['completed'].reload.clickhouse_upstream_repository_id
  end

  test 'recheck selects only previously checked missing upstreams after the cursor' do
    registry = Registry.create!(name: 'ubuntu-24.04', ecosystem: 'ubuntu', url: 'https://launchpad.net/ubuntu/noble')
    checked = { 'upstream_repository_checked' => '1.0-1' }
    packages = %w[first found homepage missing pending removed].index_with do |name|
      registry.packages.create!(name: name, ecosystem: 'ubuntu', latest_release_number: '1.0-1', metadata: checked)
    end
    packages['found'].update!(metadata: checked.merge('upstream_repository_url' => 'https://github.com/org/repo'))
    packages['homepage'].update!(metadata: checked.merge('upstream_repository_url' => 'https://github.com/org/mirror', 'upstream_repository_source' => 'homepage'))
    packages['pending'].update!(latest_release_number: '1.1-1')
    packages['removed'].update!(status: 'removed')
    UpdateUpstreamRepositoryWorker.expects(:perform_async).once.with(packages['missing'].id)
    UpdateUpstreamRepositoryWorker.expects(:perform_async).once.with(packages['homepage'].id)
    ENV.stubs(:fetch).with('REGISTRY').returns('Ubuntu-24.04')
    ENV.stubs(:fetch).with('AFTER', '').returns('first')

    capture_io { Rake::Task['packages:recheck_deb_upstreams'].execute }
  end

  test 'dedicated feeds run once while the general poll still covers other registries' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    npm = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', default: true)
    mirror = Registry.create!(name: 'mirror.example', url: 'https://mirror.example', ecosystem: 'pypi')
    pypi = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'PyPI', default: true)
    feed = '<rss><channel><item><title>example</title></item></channel></rss>'
    stub_request(:get, 'https://npm.ecosyste.ms/recent').to_return(body: '[]')
    npm_feed = stub_request(:get, "#{npm.url}/-/rss?descending=true&limit=50").to_return(body: feed)
    [mirror, pypi].each do |registry|
      stub_request(:get, "#{registry.url}/rss/updates.xml").to_return(body: feed)
      stub_request(:get, "#{registry.url}/rss/packages.xml").to_return(body: feed)
    end

    Rake::Task['packages:sync_recent_npm'].execute
    Rake::Task['packages:sync_recent_pypi'].execute
    Rake::Task['packages:sync_recent'].execute
    assert_requested :get, "#{mirror.url}/rss/updates.xml", times: 1
    assert_requested npm_feed, times: 1
    assert_requested :get, "#{pypi.url}/rss/updates.xml", times: 1

    travel 15.minutes do
      Rake::Task['packages:sync_recent'].execute
      assert_requested npm_feed, times: 2
      assert_requested :get, "#{pypi.url}/rss/updates.xml", times: 2
    end
  end

  test 'an empty dedicated poll leaves the general fallback active' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    npm = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    stub_request(:get, 'https://npm.ecosyste.ms/recent').to_return(body: '[]')
    feed = stub_request(:get, "#{npm.url}/-/rss?descending=true&limit=50").to_return(body: '<rss><channel/></rss>')

    Rake::Task['packages:sync_recent_npm'].execute
    Rake::Task['packages:sync_recent'].execute
    assert_requested feed, times: 2
  end

  test "should sync recent packages" do
    Registry.expects(:sync_all_recently_updated_packages_async).returns(:true)
    Rake::Task["packages:sync_recent"].invoke
  end

  test "should sync all packages" do
    Registry.expects(:sync_all_packages).returns(:true)
    Rake::Task["packages:sync_all"].invoke
  end

  test "should sync least recently synced packages" do
    Package.expects(:sync_least_recent_async).returns(:true)
    Rake::Task["packages:sync_least_recent"].invoke
  end

  test 'hourly sync stops starting packages after losing the lock and leaves its successor in place' do
    task = Rake::Task['packages:sync_batch_registries_outdated']
    key = "rake:lock:#{task.name}"
    registry = Registry.create!(name: 'conda', ecosystem: 'conda', url: 'https://example.org/conda')
    %w[first second].each { |name| registry.packages.create!(name: name, ecosystem: 'conda', last_synced_at: 2.months.ago) }
    Ecosystem::Conda.any_instance.stubs(:prepare_batch_sync)
    Ecosystem::Conda.any_instance.stubs(:prepare_package_batch)
    Registry.any_instance.expects(:sync_package).once.with do |_name, **_options|
      REDIS.set(key, 'next-run', ex: 60)
      true
    end
    task.execute
    assert_equal 'next-run', REDIS.get(key)
  ensure
    REDIS.del(key) if REDIS.get(key) == 'next-run'
  end

  test 'a renewable rake lock excludes contenders past its original expiry' do
    name = "test:renew:#{SecureRandom.uuid}"
    with_rake_lock(name, ttl: 2, renew: true) do |owned|
      sleep 2.2
      assert owned.call
      capture_io { with_rake_lock(name) { flunk 'A second run acquired the lock' } }
    end
    assert_nil REDIS.get("rake:lock:#{name}")
  end

  test "scheduled rake tasks exist" do
    app_config = JSON.parse(Rails.root.join('app.json').read)
    scheduled_tasks = app_config.fetch('cron')
    task_names = scheduled_tasks.filter_map do |entry|
      entry.fetch('command')[/bundle exec rake ([^ ]+)/, 1]
    end

    missing_tasks = task_names.reject { |task_name| Rake::Task.task_defined?(task_name) }
    repo_metadata_task = scheduled_tasks.find do |entry|
      entry.fetch('command') == 'bundle exec rake packages:update_repo_metadata'
    end

    assert_empty missing_tasks
    assert_equal '4,9,14,19,24,29,34,39,44,49,54,59 * * * *', repo_metadata_task.fetch('schedule')
  end

  test "backfills NuGet packages without verified metadata" do
    registry = Registry.create(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    registry.packages.create!(name: 'unchecked', ecosystem: 'nuget', metadata: {})
    registry.packages.create!(name: 'verified', ecosystem: 'nuget', metadata: { 'verified' => false })

    SyncPackageWorker.expects(:perform_bulk).with([[registry.id, 'unchecked', true]])

    Rake::Task["packages:backfill_nuget_verified"].invoke
  end

  test "backfills latest_published_release_number only for packages with versions and no latest release" do
    registry = Registry.create!(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')

    all_deprecated = registry.packages.create!(name: 'all-deprecated', ecosystem: 'rubygems')
    all_deprecated.versions.create!(number: '2.0.0', published_at: 1.year.ago, status: 'deprecated')

    deprecated_package = registry.packages.create!(name: 'deprecated-package', ecosystem: 'rubygems', status: 'deprecated')
    deprecated_package.versions.create!(number: '1.0.0', published_at: 2.years.ago)

    populated = registry.packages.create!(name: 'populated', ecosystem: 'rubygems', latest_published_release_number: '1.0.0')
    populated.versions.create!(number: '1.0.0', published_at: 2.years.ago, status: 'deprecated')

    with_latest_release = registry.packages.create!(name: 'with-latest-release', ecosystem: 'rubygems', latest_release_number: '3.0.0')
    with_latest_release.versions.create!(number: '3.0.0', published_at: 1.month.ago)

    registry.packages.create!(name: 'without-versions', ecosystem: 'rubygems')

    expected = [[all_deprecated.id], [deprecated_package.id], [populated.id]]

    setter = mock
    UpdateDetailsWorker.expects(:set).with(wait: 0.minutes).returns(setter)
    setter.expects(:perform_bulk).with { |arg| arg.sort == expected.sort }

    task = Rake::Task["packages:backfill_latest_published_release_number"]
    task.reenable
    task.invoke
  end

  test "backfills GitHub Actions release immutability" do
    registry = Registry.create(name: 'GitHub Actions', url: 'https://github.com', ecosystem: 'actions')
    first_package = registry.packages.create!(name: 'actions/checkout', ecosystem: 'actions')
    second_package = registry.packages.create!(name: 'actions/cache', ecosystem: 'actions')

    expected = [[first_package.id], [second_package.id]]
    UpdateVersionsWorker.expects(:perform_bulk).with { |arg| arg.sort == expected.sort }

    task = Rake::Task["packages:backfill_github_actions_immutability"]
    task.reenable
    task.invoke
  end

  test "nixpkgs_python_native_deps reports non-python dependencies" do
    registry = Registry.create(name: 'Nixpkgs', url: 'https://search.nixos.org', ecosystem: 'nixpkgs', packages_count: 3)

    numpy = Package.create(name: 'python311Packages.numpy', ecosystem: 'nixpkgs', registry: registry,
                           metadata: { 'upstream_ecosystem' => 'pypi' })
    version = Version.create(package: numpy, number: '1.26.4', registry: registry)
    Dependency.create(version: version, package_name: 'blas', ecosystem: 'nixpkgs', requirements: '*', kind: 'runtime')
    Dependency.create(version: version, package_name: 'pytest', ecosystem: 'nixpkgs', requirements: '*', kind: 'test')

    Package.create(name: 'python311Packages.pytest', ecosystem: 'nixpkgs', registry: registry,
                   metadata: { 'upstream_ecosystem' => 'pypi' })

    output = capture_io { Rake::Task["packages:nixpkgs_python_native_deps"].invoke }.first

    assert_match(/blas,1,numpy/, output)
    assert_no_match(/pytest/, output)
  end

  test "nixpkgs_upstream_ecosystems reports ecosystem groupings" do
    registry = Registry.create(name: 'Nixpkgs', url: 'https://search.nixos.org', ecosystem: 'nixpkgs', packages_count: 3)

    Package.create(name: 'python311Packages.requests', ecosystem: 'nixpkgs', registry: registry,
                   metadata: { 'upstream_ecosystem' => 'pypi', 'upstream_name' => 'requests' })
    Package.create(name: 'python311Packages.numpy', ecosystem: 'nixpkgs', registry: registry,
                   metadata: { 'upstream_ecosystem' => 'pypi', 'upstream_name' => 'numpy' })
    Package.create(name: 'openssl', ecosystem: 'nixpkgs', registry: registry,
                   metadata: {})

    output = capture_io { Rake::Task["packages:nixpkgs_upstream_ecosystems"].invoke }.first

    assert_match(/pypi: 2/, output)
    assert_match(/\(none\): 1/, output)
    assert_match(/Total with upstream mapping: 2/, output)
    assert_match(/Total without: 1/, output)
  end
end
