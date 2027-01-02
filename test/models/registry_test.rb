require "test_helper"
require 'support/conda_index_helper'

class RegistryTest < ActiveSupport::TestCase
  include CondaIndexHelper
  test 'forced Conda sync clears a repository fabricated from multiple homepages' do
    registry = Registry.create!(name: 'conda-forge.org', url: 'https://conda-forge.org', ecosystem: 'conda', metadata: { kind: 'conda-forge', key: 'CondaForge' })
    name = 'r-rpivottable'
    source = JSON.parse(file_fixture('conda/r-rpivottable.json').read)
    package = registry.packages.create!(name: name, ecosystem: 'conda', repository_url: 'https://github.com/smartinsightsfromdata,/smartinsightsfromdata.github.io', last_synced_at: Time.current)
    stub_forge(name, source.fetch('homepage'))
    stub_request(:get, "https://api.anaconda.org/package/conda-forge/#{name}")
      .to_return(status: 200, body: { ndownloads: 100 }.to_json)
    UpdateRepoMetadataWorker.expects(:perform_async).with(package.id)

    registry.sync_package(name, force: true)

    assert_equal '', package.reload.repository_url
    assert_equal source.fetch('homepage'), package.homepage
    assert_equal ['0.3.0'], package.versions.pluck(:number)
  end

  test 'resyncing a package with a yanked version keeps its created_at' do
    registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    ecosystem = registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: 'foo', description: 'foo' })
    ecosystem.stubs(:versions_metadata).returns([
      { number: '1.0.0', published_at: 2.years.ago, status: nil },
      { number: '0.9.0', published_at: 3.years.ago, status: 'yanked' }
    ])
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:update_repo_metadata_async)
    Package.any_instance.stubs(:sync_maintainers_async)
    Package.any_instance.stubs(:check_status)

    registry.sync_package('foo', force: true)
    package = registry.packages.find_by!(name: 'foo')
    original = package.versions.pluck(:number, :created_at).to_h

    travel 1.day do
      registry.sync_package('foo', force: true)
    end

    assert_equal original, package.versions.reload.pluck(:number, :created_at).to_h
  end

  context 'associations' do
    should have_many(:packages)
    should have_many(:versions)
  end

  context 'validations' do
    should validate_presence_of(:url)
    should validate_presence_of(:name)
    should validate_presence_of(:ecosystem)
    should validate_uniqueness_of(:name)
    should validate_uniqueness_of(:url)
  end

  setup do
    @registry = Registry.create(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
  end

  test 'all_package_names' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.expects(:all_package_names).returns(['rails', 'split', 'mocha'])
    all_package_names = @registry.all_package_names
    assert_equal all_package_names, ['rails', 'split', 'mocha']
  end

  test 'recently_updated_package_names' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.expects(:recently_updated_package_names).returns(['oj', 'rake', 'json'])
    recently_updated_package_names = @registry.recently_updated_package_names
    assert_equal recently_updated_package_names, ['oj', 'rake', 'json']
  end

  test 'recent package sync keeps the default 100 name limit for other ecosystems' do
    names = 101.times.map { |i| "package-#{i}" }
    @registry.ecosystem_instance.expects(:recently_updated_package_names).returns(names)
    SyncPackageWorker.clear

    @registry.sync_recently_updated_packages_async

    assert_equal names.first(100).map { |name| [@registry.id, name, true] }, SyncPackageWorker.jobs.map { |job| job['args'] }
  ensure
    SyncPackageWorker.clear
  end

  test 'missing_package_names' do
    @registry.packages.create(name: 'foo', ecosystem: @registry.ecosystem)
    @registry.expects(:all_package_names).returns(['foo', 'bar', 'baz'])
    assert_equal @registry.missing_package_names.sort, ['bar', 'baz']
  end

  test 'missing_package_names handles Hash from all_package_names' do
    # This can happen when an ecosystem's API returns unexpected data
    @registry.packages.create(name: 'foo', ecosystem: @registry.ecosystem)
    @registry.expects(:all_package_names).returns({'foo' => 'data', 'bar' => 'data', 'baz' => 'data'})
    assert_equal @registry.missing_package_names.sort, ['bar', 'baz']
  end

  test 'missing_package_names handles nil from all_package_names' do
    @registry.expects(:all_package_names).returns(nil)
    assert_equal @registry.missing_package_names, []
  end

  test 'missing_package_names caps at MISSING_PACKAGE_NAMES_LIMIT' do
    limit = Registry::MISSING_PACKAGE_NAMES_LIMIT
    names = (1..(limit + 200)).map { |i| "pkg-#{i}" }
    @registry.expects(:all_package_names).returns(names)
    result = @registry.missing_package_names
    assert_equal limit, result.length
    assert_equal names.first(limit), result
  end

  test 'missing_package_names stops scanning batches once cap is reached' do
    limit = Registry::MISSING_PACKAGE_NAMES_LIMIT
    names = (1..30_000).map { |i| "pkg-#{i}" }
    @registry.expects(:all_package_names).returns(names)
    @registry.packages.expects(:where).once.returns(stub(pluck: []))
    assert_equal limit, @registry.missing_package_names.length
  end

  test 'missing_package_names warns when exactly at the cap' do
    limit = Registry::MISSING_PACKAGE_NAMES_LIMIT
    names = (1..limit).map { |i| "pkg-#{i}" }
    @registry.expects(:all_package_names).returns(names)
    Rails.logger.expects(:warn).with { |msg| msg.include?("found #{limit} names") && !msg.include?("#{limit}+") }
    assert_equal limit, @registry.missing_package_names.length
  end

  test 'existing_package_names' do
    @registry.save
    @registry.packages.create(name: 'foo', ecosystem: @registry.ecosystem)
    assert_equal @registry.existing_package_names, ['foo']
  end

  test 'sync_all_packages' do
    @registry.expects(:all_package_names).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_packages).with(['foo', 'bar', 'baz'])
    @registry.sync_all_packages
  end
  
  test 'sync_missing_packages' do
    @registry.expects(:missing_package_names).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_packages).with(['foo', 'bar', 'baz'])
    @registry.sync_missing_packages
  end
  
  test 'sync_recently_updated_packages' do
    @registry.expects(:recently_updated_package_names_excluding_recently_synced).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_package).with('foo', force: true)
    @registry.expects(:sync_package).with('bar', force: true)
    @registry.expects(:sync_package).with('baz', force: true)
    @registry.sync_recently_updated_packages
  end

  test 'sync_all_packages_async' do
    @registry.expects(:all_package_names).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_packages_async).with(['foo', 'bar', 'baz'])
    @registry.sync_all_packages_async
  end
  
  test 'sync_missing_packages_async' do
    @registry.expects(:missing_package_names).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_packages_async).with(['foo', 'bar', 'baz'], period: 1.hour)
    @registry.sync_missing_packages_async
  end

  test 'sync_missing_packages_async delegates incremental discovery to the ecosystem' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.expects(:sync_missing_packages_incrementally?).returns(true)
    ecosystem.expects(:sync_missing_packages_async).returns(2)
    @registry.expects(:missing_package_names).never
    assert_equal 2, @registry.sync_missing_packages_async
  end
  
  test 'sync_recently_updated_packages_async' do
    @registry.expects(:recently_updated_package_names).returns(['foo', 'bar', 'baz'])
    @registry.expects(:sync_packages_async).with(['foo', 'bar', 'baz'], period: 15.minutes, force: true)
    @registry.sync_recently_updated_packages_async
  end

  test 'sync_recently_updated_packages_async passes period through' do
    @registry.expects(:recently_updated_package_names).returns(['foo'])
    @registry.expects(:sync_packages_async).with(['foo'], period: 5.minutes, force: true)
    @registry.sync_recently_updated_packages_async(period: 5.minutes)
  end

  test 'sync_recently_updated_packages_async skips batch-sync ecosystems' do
    @registry.stubs(:sync_in_batches?).returns(true)
    @registry.expects(:sync_recently_updated_packages).never
    @registry.expects(:sync_packages_async).never
    assert_nil @registry.sync_recently_updated_packages_async
  end

  test 'the hourly job refreshes outdated packages in batch registries and skips individual-sync registries' do
    offline = Registry.create!(name: 'offline', url: 'https://example.org/offline', ecosystem: 'conda', metadata: { key: 'Main', kind: 'anaconda' })
    %w[first second].each { |name| offline.packages.create!(name: name, ecosystem: 'conda', last_synced_at: 2.months.ago) }
    failed_index = stub_request(:get, 'https://repo.anaconda.com/pkgs/main/channeldata.json').to_return(status: 503, body: '{"error":"offline"}')
    registry = Registry.create!(name: 'conda-forge.org', url: 'https://conda-forge.org', ecosystem: 'conda', metadata: { kind: 'conda-forge', key: 'CondaForge' })
    name = 'r-rpivottable'
    outdated_at = 2.months.ago
    package = registry.packages.create!(name: name, ecosystem: 'conda', last_synced_at: outdated_at)
    fresh = registry.packages.create!(name: 'recent', ecosystem: 'conda', last_synced_at: Time.current)
    removed = registry.packages.create!(name: 'gone', ecosystem: 'conda', status: 'removed', last_synced_at: outdated_at)
    gem = @registry.packages.create!(name: 'rails', ecosystem: 'rubygems', last_synced_at: outdated_at)
    bower = Registry.create!(name: 'bower.io', url: 'https://bower.io', ecosystem: 'bower')
    component = bower.packages.create!(name: 'jquery', ecosystem: 'bower', last_synced_at: outdated_at)
    Ecosystem::Bower.any_instance.expects(:package_metadata).never
    source = JSON.parse(file_fixture('conda/r-rpivottable.json').read)
    stub_forge(name, source.fetch('homepage'))
    stub_request(:get, "https://api.anaconda.org/package/conda-forge/#{name}").to_return(body: '{}')
    Registry.any_instance.expects(:all_package_names).never
    Ecosystem::Rubygems.any_instance.expects(:package_metadata).never

    Registry.sync_in_batches_outdated

    assert_requested failed_index, times: 1
    assert_equal 2, offline.packages.active.outdated.count
    assert_equal ['0.3.0'], package.versions.pluck(:number)
    assert_operator package.reload.last_synced_at, :>, fresh.last_synced_at
    assert_equal outdated_at.to_i, removed.reload.last_synced_at.to_i
    assert_equal outdated_at.to_i, gem.reload.last_synced_at.to_i
    assert_equal outdated_at.to_i, component.reload.last_synced_at.to_i
  end
  
  test 'sync_packages' do
    @registry.expects(:sync_package).with('foo', force: false)
    @registry.expects(:sync_package).with('bar', force: false)
    @registry.sync_packages(['foo', 'bar'])
  end

  test 'sync_packages_async' do
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "foo"], [@registry.id, "bar"]])
    @registry.sync_packages_async(['foo', 'bar'])
  end

  test 'sync_packages_async caps at sync_budget for throttled registries' do
    @registry.rate_limit = 1
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "a"], [@registry.id, "b"]])
    @registry.sync_packages_async(%w[a b c d], period: 2.seconds)
  end

  test 'recent update syncs retain the registry budget when forcing workers' do
    @registry.rate_limit = 1
    @registry.expects(:recently_updated_package_names).returns(%w[a b c d])
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, 'a', true], [@registry.id, 'b', true]])

    @registry.sync_recently_updated_packages_async(period: 2.seconds)
  end

  test 'deferred release refreshes count toward the registry budget' do
    @registry.save!
    @registry.rate_limit = 1
    package = @registry.packages.create!(name: 'a', ecosystem: @registry.ecosystem, last_synced_at: 5.minutes.ago)
    @registry.expects(:recently_updated_package_names).returns(%w[a b c d])
    SyncPackageWorker.expects(:perform_at).with(package.last_synced_at + 10.minutes, @registry.id, 'a', true)
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, 'b', true]])

    @registry.sync_recently_updated_packages_async(period: 2.seconds)
  end

  test 'sync_packages_async is uncapped when rate_limit is nil' do
    assert_nil @registry.rate_limit
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "a"], [@registry.id, "b"], [@registry.id, "c"]])
    @registry.sync_packages_async(%w[a b c], period: 1.second)
  end

  test 'sync_package removes the misnamed record with its versions and dependencies' do
    registry = Registry.create!(name: 'swiftpackageindex.com', url: 'https://swiftpackageindex.com', ecosystem: 'swiftpm')
    canonical = registry.packages.create!(name: 'github.com/ggerganov/llama.cpp', ecosystem: 'swiftpm', last_synced_at: 1.hour.ago)
    misnamed = registry.packages.build(name: 'github.com/ggerganov/llama.cpp/', ecosystem: 'swiftpm')
    misnamed.save!(validate: false)
    version = misnamed.versions.create!(number: 'b1000')
    version.dependencies.create!(ecosystem: 'swiftpm', package_name: 'github.com/apple/swift-syntax', requirements: '*')
    registry.ecosystem_instance.stubs(:package_metadata).with('github.com/ggerganov/llama.cpp/').returns({ name: 'github.com/ggerganov/llama.cpp' })

    registry.sync_package('github.com/ggerganov/llama.cpp/')

    assert_not Package.exists?(misnamed.id)
    assert_not Version.exists?(version.id)
    assert_not Dependency.exists?(version_id: version.id)
    assert Package.exists?(canonical.id)
  end

  test 'sync_package does not fetch or save a new name that is unsafe in a URL' do
    registry = Registry.create!(name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage')

    ['aeson?x=1', 'aeson#x', 'aes%6Fn', "aeson\n"].each do |name|
      assert_equal false, registry.sync_package(name), name.inspect
    end

    assert_empty registry.packages
    assert_not_requested :any, /.*/
  end

  test 'sync_package does not save a URL unsafe name returned by the registry' do
    registry = Registry.create!(name: 'hackage.haskell.org', url: 'https://hackage.haskell.org', ecosystem: 'hackage')
    registry.ecosystem_instance.stubs(:package_metadata).with('aeson').returns({ name: 'aeson?x=1' })
    registry.ecosystem_instance.stubs(:package_metadata).with('aeson/').returns({ name: 'aeson/' })

    assert_equal false, registry.sync_package('aeson')
    assert_equal false, registry.sync_package('aeson/')
    assert_empty registry.packages
  end

  test 'sync_package' do
    # TODO stub ecosystem_instance calls instead
    stub_request(:get, "https://rubygems.org/api/v1/gems/rubystats.json")
      .to_return({ status: 200, body: file_fixture('rubygems/rubystats.json') })
    stub_request(:get, "https://rubygems.org/api/v1/versions/rubystats.json")
      .to_return({ status: 200, body: file_fixture('rubygems/rubystats-versions.json') })
      stub_request(:head, "https://rubygems.org/api/v1/versions/rubystats.json")
      .to_return({ status: 200, body: file_fixture('rubygems/rubystats-versions.json') })
    stub_request(:get, "https://rubygems.org/api/v2/rubygems/rubystats/versions/0.3.0.json?platform=ruby")
      .to_return({ status: 200, body: file_fixture('rubygems/0.3.0.json') })
    stub_request(:get, "https://rubygems.org/api/v2/rubygems/rubystats/versions/0.2.6.json?platform=ruby")
      .to_return({ status: 200, body: file_fixture('rubygems/0.2.6.json') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/phillbaker/rubystats")
      .to_return({ status: 200, body: file_fixture('rubygems/lookup?url=https:%2F%2Fgithub.com%2Fphillbaker%2Frubystats'), headers: {content_type: 'application/json'} })
    stub_request(:get, "https://issues.ecosyste.ms/api/v1/hosts/GitHub/repositories/phillbaker/rubystats")
      .to_return({ status: 200 })
    stub_request(:get, "https://issues.ecosyste.ms/api/v1/hosts/GitHub/repositories/phillbaker/rubystats/ping")
      .to_return({ status: 200 })

    package = @registry.sync_package('rubystats')
    package.reload
    assert package.id
    assert_equal package.name, 'rubystats'
    assert_equal package.registry, @registry
    assert_equal package.versions.length, 2
    assert_equal package.versions.sort.first.dependencies.length, 2
    assert_equal package.versions.sort.last.dependencies.length, 1
  end

  test 'sync_package persists the npm latest dist-tag on initial sync and resync' do
    registry = Registry.create!(name: 'registry.npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    metadata = {
      '_id' => 'fresh',
      'dist-tags' => { 'latest' => '0.5.2' },
      'versions' => {
        '0.5.2' => { 'name' => 'fresh', 'version' => '0.5.2', 'license' => 'MIT' },
        '2.0.0' => { 'name' => 'fresh', 'version' => '2.0.0', 'license' => 'MIT' }
      },
      'time' => { '0.5.2' => '2017-09-24T00:00:00Z', '2.0.0' => '2024-08-31T00:00:00Z' }
    }
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/fresh')
      .to_return(status: 200, body: { downloads: 100 }.to_json)

    %w[0.5.2 2.0.0].each do |latest|
      metadata['dist-tags']['latest'] = latest
      stub_request(:get, 'https://registry.npmjs.org/fresh')
        .to_return(status: 200, body: metadata.to_json)

      package = Registry.find(registry.id).sync_package('fresh', force: true).reload

      assert_equal latest, package.latest_release_number
      assert_equal Time.iso8601(metadata['time'][latest]), package.latest_release_published_at
      assert_equal [latest], package.versions.where(latest: true).pluck(:number)
      assert_equal 2, package.versions.count
    end
  end

  test 'npm sync preserves repository declarations across releases and monorepo packages' do
    registry = Registry.create!(name: 'registry.npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    old_repository = 'git+https://github.com/example/previous.git'

    %w[core parser].each do |component|
      name = "@example/#{component}"
      repository = { 'type' => 'git', 'url' => 'git+https://github.com/example/monorepo.git', 'directory' => "packages/#{component}" }
      source = { '_id' => name, 'versions' => {}, 'time' => {}, 'maintainers' => [] }
      stub_request(:get, "https://api.npmjs.org/downloads/point/last-month/#{name}")
        .to_return(status: 200, body: { downloads: 100 }.to_json)

      { '1.0.0' => old_repository, '2.0.0' => repository }.each do |number, declaration|
        source['versions'][number] = { 'name' => name, 'version' => number, 'license' => 'MIT', 'repository' => declaration }
        source['dist-tags'] = { 'latest' => number }
        stub_request(:get, "https://registry.npmjs.org/#{name.gsub('/', '%2F')}")
          .to_return(status: 200, body: source.to_json)

        SyncPackageWorker.new.perform(registry.id, name, true)

        package = registry.packages.find_by!(name: name).reload
        assert_equal declaration, package.metadata['repository']
        assert_equal declaration, package.versions.find_by!(number: number).metadata['repository']
        assert_equal old_repository, package.versions.find_by!(number: '1.0.0').metadata['repository']
      end

      assert_equal 'https://github.com/example/monorepo', registry.packages.find_by!(name: name).repository_url
    end
  end

  test 'npm sync preserves a directory-only repository without a package fallback' do
    registry = Registry.create!(name: 'registry.npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    repository = { 'directory' => 'packages/core' }
    source = {
      '_id' => '@example/core',
      'homepage' => 'https://github.com/example/monorepo',
      'dist-tags' => { 'latest' => '1.0.0' },
      'time' => { '1.0.0' => '2026-01-01T00:00:00Z' },
      'maintainers' => [],
      'versions' => {
        '1.0.0' => { 'name' => '@example/core', 'version' => '1.0.0', 'license' => 'MIT', 'repository' => repository }
      }
    }
    stub_request(:get, 'https://registry.npmjs.org/@example%2Fcore')
      .to_return(status: 200, body: source.to_json)
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/@example/core')
      .to_return(status: 200, body: { downloads: 100 }.to_json)

    SyncPackageWorker.new.perform(registry.id, '@example/core', true)

    package = registry.packages.find_by!(name: '@example/core').reload
    assert_equal repository, package.metadata['repository']
    assert_equal repository, package.versions.find_by!(number: '1.0.0').metadata['repository']
    assert_equal 'https://github.com/example/monorepo', package.repository_url
  end

  test 'sync_package persists two-component PyPI releases on initial sync and resync' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    releases = {
      '2022.7.1' => '2023-01-01T00:00:00Z',
      '2026.4' => '2026-09-01T00:00:00Z'
    }
    metadata = { 'info' => { 'name' => 'pytz', 'license' => 'MIT' }, 'releases' => {} }
    stub_request(:get, 'https://pypistats.org/api/packages/pytz/recent')
      .to_return(status: 200, body: { data: { last_month: 100 } }.to_json)

    releases.each do |number, published_at|
      metadata['releases'][number] = [{
        'filename' => "pytz-#{number}.tar.gz",
        'upload_time' => published_at,
        'digests' => { 'sha256' => 'a' * 64 },
        'url' => "https://files.pythonhosted.org/packages/pytz-#{number}.tar.gz",
        'yanked' => false,
        'packagetype' => 'sdist',
        'python_version' => 'source'
      }]
      stub_request(:get, "https://pypi.org/pypi/pytz/#{number}/json")
        .to_return(status: 200, body: { info: { name: 'pytz', version: number, license: 'MIT', requires_dist: [] } }.to_json)
      stub_request(:get, 'https://pypi.org/pypi/pytz/json')
        .to_return(status: 200, body: metadata.to_json)

      package = Registry.find(registry.id).sync_package('pytz', force: true).reload

      assert_equal 'pypi', package.ecosystem
      assert_equal number, package.latest_release_number
      assert_equal Time.iso8601(published_at), package.latest_release_published_at
      assert_equal [number], package.versions.where(latest: true).pluck(:number)
      assert_equal metadata['releases'].length, package.versions.count
    end
  end

  test 'sync_package selects the latest active Bazel release' do
    registry = Registry.create!(name: 'registry.bazel.build', url: 'https://registry.bazel.build', ecosystem: 'Bazel')
    ecosystem = registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).with('protobuf').returns(
      name: 'protobuf',
      versions: ['3.19.6', '35.1', '36.0-rc2', '36.0', '36.0.bcr.1']
    )
    ecosystem.stubs(:versions_metadata).returns([
      { number: '3.19.6', status: nil, published_at: 1.day.ago },
      { number: '35.1', status: nil, published_at: 2.days.ago },
      { number: '36.0-rc2', status: nil, published_at: 3.days.ago },
      { number: '36.0', status: 'yanked', published_at: 4.days.ago },
      { number: '36.0.bcr.1', status: nil, published_at: 1.month.ago }
    ])
    ecosystem.stubs(:dependencies_metadata).returns([])
    registry.stubs(:sync_maintainers)
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    package = registry.sync_package('protobuf')

    assert_equal '36.0.bcr.1', package.reload.latest_release_number
    assert_equal '36.0.bcr.1', package.versions.find_by!(latest: true).number
  end

  test 'sync_package returns false when package_metadata name is blank' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: '', description: 'Test' })

    result = @registry.sync_package('some-package')
    assert_equal false, result
    assert_nil @registry.packages.find_by(name: '')
  end

  test 'sync_package returns false when package_metadata name is nil' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: nil, description: 'Test' })

    result = @registry.sync_package('some-package')
    assert_equal false, result
  end

  test 'sync_package forwards an indexed version and updates last_synced_at' do
    ecosystem = @registry.ecosystem_instance
    ecosystem.expects(:package_metadata).with('newpkg', version: '1.2.3').returns({ name: 'newpkg' })
    ecosystem.stubs(:versions_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    package = @registry.sync_package('newpkg', version: '1.2.3')

    assert package.persisted?
    assert package.last_synced_at
  end

  test 'sync_package resolves a Go subpackage through its containing module' do
    registry = Registry.create!(default: true, name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    subpackage = 'github.com/aws/aws-sdk-go-v2/internal/rand'
    module_path = 'github.com/aws/aws-sdk-go-v2'
    stub_go_subpackage(subpackage, module_path, ['v1.47.0'])

    package = registry.sync_package(subpackage)

    assert package.persisted?
    assert_equal subpackage, package.name
    assert_equal module_path, package.metadata['module_path']
    assert_equal 'active', package.read_attribute(:status)
    assert_equal 'v1.47.0', package.latest_release_number
    assert_equal 'v1.47.0', package.latest_version.number
    assert_equal ['v1.47.0'], package.versions.pluck(:number)
    assert_equal "https://proxy.golang.org/cached-only/#{module_path}/@v/v1.47.0.zip",
      package.latest_version.download_url
  end

  test 'sync_package restores removed versions for a Go subpackage' do
    registry = Registry.create!(default: true, name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    subpackage = 'github.com/aws/aws-sdk-go-v2/internal/rand'
    module_path = 'github.com/aws/aws-sdk-go-v2'
    package = registry.packages.create!(
      name: subpackage,
      ecosystem: 'go',
      status: 'removed',
      last_synced_at: 2.days.ago
    )
    old_version = package.versions.create!(number: 'v1.41.6', status: 'removed', registry: registry)
    stub_go_subpackage(subpackage, module_path, ['v1.47.0', 'v1.41.6'])

    registry.sync_package(subpackage)

    assert_equal 'active', package.reload.read_attribute(:status)
    assert_equal module_path, package.metadata['module_path']
    assert_nil old_version.reload.status
    assert_equal 'v1.47.0', package.latest_release_number
    assert_equal ['v1.41.6', 'v1.47.0'], package.versions.active.order(:number).pluck(:number)
  end

  test 'sync_package clears stale module_path when Go package resolves as its own module' do
    registry = Registry.create!(default: true, name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'go')
    name = 'github.com/aws/aws-sdk-go-v2/service/s3'
    package = registry.packages.create!(
      name: name,
      ecosystem: 'go',
      metadata: { 'module_path' => 'github.com/aws/aws-sdk-go-v2' },
      last_synced_at: 2.days.ago
    )
    stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true")
      .to_return(status: 200, body: Oj.dump(path: name, version: 'v1.0.0', repoUrl: 'https://github.com/aws/aws-sdk-go-v2', licenses: [{ types: ['Apache-2.0'] }]))
    stub_request(:get, "https://pkg.go.dev/v1/package/#{name}")
      .to_return(status: 200, body: Oj.dump(modulePath: name, version: 'v1.0.0', path: name, synopsis: 'Package s3'))
    stub_request(:get, "https://pkg.go.dev/v1/versions/#{name}?limit=1000")
      .to_return(status: 200, body: Oj.dump(items: [{ modulePath: name, version: 'v1.0.0', commitTime: Time.utc(2026, 9, 9).iso8601, retracted: false, deprecated: false }]))
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/v1.0.0.mod")
      .to_return(status: 200, body: "module #{name}\n")

    registry.sync_package(name)

    package.reload
    assert_nil package.metadata
    assert_equal "https://proxy.golang.org/cached-only/#{name}/@v/v1.0.0.zip", package.latest_version.download_url
  end

  test 'sync_package_async' do
    SyncPackageWorker.expects(:perform_async).with(@registry.id, 'split')
    @registry.sync_package_async('split')
  end

  test 'sync_maintainers skips hidden identities and syncs visible maintainers' do
    package = @registry.packages.create!(name: 'some-package', ecosystem: @registry.ecosystem)
    @registry.maintainers.create!(uuid: 'old-uuid', login: 'blockeduser', packages_count: Maintainer::TOMBSTONE_PACKAGES_COUNT)
    @registry.ecosystem_instance.expects(:maintainers_metadata).with(package.name).returns([
      {uuid: 'new-uuid', login: 'blockeduser'},
      {uuid: 'visible-uuid', login: 'visibleuser'}
    ])

    @registry.sync_maintainers(package)

    assert_equal ['visibleuser'], package.maintainers.reload.pluck(:login)
    assert_nil @registry.maintainers.find_by(uuid: 'new-uuid')
    assert_equal 1, package.reload.maintainers_count
  end

  test 'sync_maintainers keeps maintainers when the ecosystem returns an empty list' do
    package = @registry.packages.create!(name: 'some-package', ecosystem: @registry.ecosystem)
    @registry.ecosystem_instance.stubs(:maintainers_metadata).returns([{uuid: 'visible-uuid', login: 'visibleuser'}], [])

    2.times { @registry.sync_maintainers(package) }

    assert_equal ['visibleuser'], package.maintainers.reload.pluck(:login)
  end

  test 'sync_package emits package.created and version.created for new package' do
    LiveEvent.stubs(:enabled?).returns(true)

    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: 'newpkg' })
    ecosystem.stubs(:versions_metadata).returns([{ number: '1.0.0', published_at: Time.now }])
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    Package.any_instance.expects(:emit_new_package_event).once
    Package.any_instance.expects(:emit_new_version_events).with do |records|
      records.length == 1 && records.first.is_a?(Version) && records.first.number == '1.0.0'
    end

    @registry.sync_package('newpkg')
  end

  test 'sync_package does not emit package.created for existing package' do
    LiveEvent.stubs(:enabled?).returns(true)
    @registry.packages.create(name: 'existing', ecosystem: 'rubygems', last_synced_at: 2.days.ago)

    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: 'existing' })
    ecosystem.stubs(:versions_metadata).returns([])
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    Package.any_instance.expects(:emit_new_package_event).never

    @registry.sync_package('existing')
  end

  test 'sync_package does not emit version.created for status updates to existing versions' do
    LiveEvent.stubs(:enabled?).returns(true)
    pkg = @registry.packages.create(name: 'existing', ecosystem: 'rubygems', last_synced_at: 2.days.ago)
    pkg.versions.create(number: '1.0.0', registry_id: @registry.id)

    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: 'existing' })
    ecosystem.stubs(:versions_metadata).returns([{ number: '1.0.0', status: 'yanked' }])
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    Package.any_instance.expects(:emit_new_version_events).never

    @registry.sync_package('existing')
  end

  test 'sync_package skips unchanged releases and applies status changes alongside new releases' do
    package = @registry.packages.create!(name: 'example', ecosystem: 'rubygems')
    %w[1.0.0 1.1.0].each do |number|
      package.versions.create!(number: number, registry_id: @registry.id, published_at: 1.year.ago)
    end
    original = package.versions.find_by!(number: '1.0.0').published_at
    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: package.name })
    ecosystem.stubs(:versions_metadata).returns([
      { 'number' => '1.0.0', 'status' => nil, 'published_at' => Time.current },
      { 'number' => '1.1.0', 'status' => 'yanked' },
      { 'number' => '1.2.0', 'status' => nil },
      { 'number' => '1.2.0', 'status' => nil }
    ])
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    @registry.sync_package(package.name, force: true)

    assert_equal original, package.versions.find_by!(number: '1.0.0').published_at
    assert_equal [['1.0.0', nil], ['1.1.0', 'yanked'], ['1.2.0', nil]], package.versions.order(:number).pluck(:number, :status)
  end

  test 'sync_package skips version reload when LiveEvent disabled' do
    LiveEvent.stubs(:enabled?).returns(false)

    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:package_metadata).returns({ name: 'newpkg' })
    versions_metadata = [{ number: '1.0.0' }]
    ecosystem.stubs(:versions_metadata).returns(versions_metadata)
    ecosystem.expects(:update_existing_versions).with do |package, metadata|
      package.name == 'newpkg' && metadata == versions_metadata
    end
    ecosystem.stubs(:dependencies_metadata).returns([])
    Package.any_instance.stubs(:check_status)
    Package.any_instance.stubs(:update_repo_metadata_async)

    Package.any_instance.expects(:emit_new_version_events).never

    @registry.sync_package('newpkg')
  end

  test 'sync_all_recently_updated_packages_async' do
    @registry.expects(:sync_recently_updated_packages_async).returns(true)
    Registry.stubs(:frequently_synced).returns([@registry])
    Registry.sync_all_recently_updated_packages_async
  end

  test 'recent polling continues after a registry feed fails without advancing its cursor' do
    clojars = Registry.create!(name: 'Clojars failure', url: 'https://clojars-failure.example', ecosystem: 'clojars',
      metadata: {'clojars_release_feed' => {'from' => '2026-11-13T12:00:00.000Z'}})
    stub_request(:get, 'https://clojars.org/api/release-feed')
      .with(query: {from: '2026-11-13T12:00:00.000Z'})
      .to_return(status: 503)
    @registry.expects(:sync_recently_updated_packages_async)
    Registry.stubs(:frequently_synced).returns([clojars, @registry])
    Rails.logger.expects(:error).with(regexp_matches(/Clojars failure.*HTTP 503/))

    Registry.sync_all_recently_updated_packages_async

    assert_equal '2026-11-13T12:00:00.000Z', clojars.reload.metadata.dig('clojars_release_feed', 'from')
  end

  test 'Registry.sync_all_packages_async' do
    @registry.expects(:sync_all_packages_async).returns(true)
    scope = stub
    scope.stubs(:find_each).yields(@registry)
    Registry.stubs(:frequently_synced).returns(scope)
    Registry.sync_all_packages_async
  end

  test 'sync_package does not trigger N+1 when checking for existing dependencies' do
    # Create package with existing versions that have dependencies
    package = @registry.packages.create!(name: 'test-package', ecosystem: @registry.ecosystem)

    # Create 10 versions with dependencies
    10.times do |i|
      version = package.versions.create!(
        number: "1.0.#{i}",
        published_at: Time.now - i.days,
        registry_id: @registry.id
      )
      version.dependencies.create!(
        package_name: "dependency-#{i}",
        requirements: "~> 1.0",
        kind: "runtime",
        ecosystem: @registry.ecosystem
      )
    end

    # Stub HTTP requests
    stub_request(:get, "https://rubygems.org/api/v1/gems/test-package.json")
      .to_return(status: 200, body: '{"name":"test-package"}', headers: {'Content-Type' => 'application/json'})
    stub_request(:head, "https://rubygems.org/api/v1/versions/test-package.json")
      .to_return(status: 200, body: "", headers: {})

    # Mock the ecosystem_instance to return new versions
    ecosystem = @registry.ecosystem_instance

    # Mock package_metadata
    package_metadata = {
      name: 'test-package',
      description: 'Test package',
      versions: ['1.0.0', '1.0.1', '1.0.2', '1.0.3', '1.0.4', '1.0.5', '1.0.6', '1.0.7', '1.0.8', '1.0.9', '1.0.10']
    }

    ecosystem.stubs(:package_metadata).returns(package_metadata)

    # Mock versions_metadata to return one new version
    ecosystem.stubs(:versions_metadata).returns([
      { number: '1.0.10', published_at: Time.now }
    ])

    # Mock dependencies_metadata
    ecosystem.stubs(:dependencies_metadata).returns([])

    # Track queries that check for dependencies
    dependency_check_queries = []
    ActiveSupport::Notifications.subscribe('sql.active_record') do |_name, _start, _finish, _id, payload|
      sql = payload[:sql]
      if sql.include?('dependencies') && sql.include?('version_id')
        dependency_check_queries << sql
      end
    end

    # Sync the package
    @registry.sync_package('test-package', force: true)

    ActiveSupport::Notifications.unsubscribe('sql.active_record')

    # We should have at most 2 queries related to dependencies:
    # 1. One query to fetch version IDs that have dependencies (the fix we added)
    # 2. Possibly one insert query for new dependencies
    # We should NOT have N individual queries checking if each version has dependencies
    assert dependency_check_queries.count < 5,
      "Expected less than 5 dependency-related queries, but got #{dependency_check_queries.count}. This suggests N+1 is still present."
  end

  test 'calculate_growth_stats uses incremental counting' do
    # Create packages across multiple years
    @registry.packages.create!(name: 'pkg1', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2020, 6, 15))
    @registry.packages.create!(name: 'pkg2', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2021, 3, 10))
    @registry.packages.create!(name: 'pkg3', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2021, 8, 20))

    @registry.calculate_growth_stats(force: true)

    stat_2020 = @registry.registry_growth_stats.find_by(year: 2020)
    stat_2021 = @registry.registry_growth_stats.find_by(year: 2021)

    # 2020: 1 new, 1 cumulative
    assert_equal 1, stat_2020.new_packages_count
    assert_equal 1, stat_2020.packages_count

    # 2021: 2 new, 3 cumulative (1 + 2)
    assert_equal 2, stat_2021.new_packages_count
    assert_equal 3, stat_2021.packages_count
  end

  test 'icon_url returns github avatar by default' do
    @registry.github = 'rubygems'
    assert_equal 'https://github.com/rubygems.png', @registry.icon_url
  end

  test 'icon_url returns metadata icon_url when present' do
    @registry.github = 'rubygems'
    @registry.metadata = {'icon_url' => 'https://example.com/custom-logo.png'}
    assert_equal 'https://example.com/custom-logo.png', @registry.icon_url
  end

  test 'calculate_growth_stats preserves running totals when skipping years' do
    # Create packages across multiple years
    @registry.packages.create!(name: 'pkg1', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2020, 6, 15))
    @registry.packages.create!(name: 'pkg2', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2021, 3, 10))

    # Calculate stats only up to 2021 by manually creating records
    @registry.registry_growth_stats.create!(year: 2020, packages_count: 1, new_packages_count: 1, versions_count: 0, new_versions_count: 0)
    @registry.registry_growth_stats.create!(year: 2021, packages_count: 2, new_packages_count: 1, versions_count: 0, new_versions_count: 0)

    # Add a package in 2022
    @registry.packages.create!(name: 'pkg3', ecosystem: @registry.ecosystem, first_release_published_at: Date.new(2022, 1, 5))

    # Run without force - should skip 2020, 2021 but calculate 2022 with correct running totals
    @registry.calculate_growth_stats(force: false)

    stat_2022 = @registry.registry_growth_stats.find_by(year: 2022)

    # Should pick up running total from skipped 2021 (2) and add new package
    assert_equal 1, stat_2022.new_packages_count
    assert_equal 3, stat_2022.packages_count
  end

  test 'merge_metadata_key preserves keys written by another connection after load' do
    @registry.update!(metadata: { 'rate_limit' => 1 })
    stale = Registry.find(@registry.id)
    Registry.where(id: @registry.id).update_all("metadata = (metadata::jsonb || '{\"rate_limit\":5}'::jsonb)::json")
    stale.merge_metadata_key('download_counts_cursor', 'zzz')
    fresh = Registry.find(@registry.id)
    assert_equal 5, fresh.metadata['rate_limit']
    assert_equal 'zzz', fresh.metadata['download_counts_cursor']
  end

  test 'merge_metadata_key handles empty metadata' do
    @registry.update_column(:metadata, nil)
    @registry.merge_metadata_key('download_counts_cursor', 'abc')
    assert_equal 'abc', @registry.metadata['download_counts_cursor']
  end

  test 'merge_metadata_key preserves value type' do
    @registry.merge_metadata_key('rate_limit', 0.5)
    assert_equal 0.5, @registry.reload.metadata['rate_limit']
    @registry.merge_metadata_key('rate_limit', 3)
    assert_equal 3, @registry.reload.metadata['rate_limit']
    assert_kind_of Numeric, @registry.metadata['rate_limit']
  end

  test 'throttled_ids returns registries with a rate_limit' do
    Registry.reset_throttle_cache
    throttled = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', metadata: { 'rate_limit' => 1 })
    ids = Registry.throttled_ids
    assert_includes ids, throttled.id
    refute_includes ids, @registry.id
  ensure
    Registry.reset_throttle_cache
  end

  test 'sync_budget returns rate_limit times period seconds' do
    @registry.rate_limit = 2
    assert_equal 1800, @registry.sync_budget(15.minutes)
    @registry.rate_limit = nil
    assert_nil @registry.sync_budget(15.minutes)
  end

  test 'sync_budget floors fractional rate_limit' do
    @registry.rate_limit = 0.5
    assert_equal 450, @registry.sync_budget(15.minutes)
  end

  test 'rate_limit accepts positive floats and rejects zero' do
    @registry.rate_limit = 0.5
    assert @registry.valid?
    @registry.rate_limit = 0
    refute @registry.valid?
    @registry.rate_limit = -1
    refute @registry.valid?
  end

  test 'throttle_limit_for and throttle_period_for handle integer, fractional, and nil rate limits' do
    Registry.reset_throttle_cache
    fast = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm', metadata: { 'rate_limit' => 3 })
    slow = Registry.create!(name: 'artifacthub.io', url: 'https://artifacthub.io', ecosystem: 'helm', metadata: { 'rate_limit' => 0.5 })

    assert_equal 3, Registry.throttle_limit_for(fast.id)
    assert_equal 1, Registry.throttle_period_for(fast.id)

    assert_equal 1, Registry.throttle_limit_for(slow.id)
    assert_equal 2, Registry.throttle_period_for(slow.id)

    assert_nil Registry.throttle_limit_for(@registry.id)
    assert_equal 1, Registry.throttle_period_for(@registry.id)
  ensure
    Registry.reset_throttle_cache
  end

  test 'scheduling still respects stored lifecycle status when configuration cannot be loaded' do
    broken = Registry.create!(name: 'closed.example', url: 'https://closed.example', ecosystem: 'rubygems',
                              metadata: { lifecycle: { status: 'read_only' } })
    YAML.stubs(:safe_load_file).raises(Psych::SyntaxError.new('config', 1, 1, 0, 'invalid', ''))
    RegistryLifecycle.stubs(:read_only_names).returns(RegistryLifecycle.load_mapping('read_only_registries').keys)
    RegistryLifecycle.stubs(:archived_releases).returns(RegistryLifecycle.load_mapping('distro_releases'))
    Ecosystem::Docker.stubs(:scheduled_sync?).returns(true)

    assert_predicate broken, :read_only?
    assert_equal [@registry], Registry.frequently_synced.where(id: [broken, @registry]).to_a
  end

  test 'scheduled refreshes skip archived releases without retiring the entire importer' do
    archived, current = %w[24.10 24.04].map do |version|
      Registry.create!(name: "ubuntu-#{version}", ecosystem: 'Ubuntu', version: version,
                       url: "https://example.org/ubuntu/#{version}")
    end
    current.update!(metadata: { lifecycle: { support_end: '2020-01-01' } })
    registries = [archived, current, @registry]
    packages = registries.map { |r| r.packages.create!(name: 'example', ecosystem: r.ecosystem) }
    @registry.update!(metadata: { lifecycle: { status: 'read_only' } })

    assert_equal [current], registries.reject(&:read_only?)
    assert_equal [current], Registry.frequently_synced.where(id: registries).to_a
    assert_equal [packages.second], Package.frequently_synced.where(id: packages).to_a
    archived.sync_missing_packages_async
    archived.sync_recently_updated_packages_async
    archived.sync_one_percent_of_packages
  end

  test 'sync_one_percent_of_packages caps at sync_budget' do
    @registry.stubs(:one_percent_of_packages_count).returns(4000)
    @registry.rate_limit = 1
    scope = mock
    @registry.stubs(:pending_package_syncs).returns([0, 0])
    scope.expects(:limit).with(1200).returns(stub(pluck: []))
    @registry.packages.stubs(:active).returns(stub(outdated: stub(order: scope)))
    @registry.sync_one_percent_of_packages(period: 20.minutes)
  end

  test 'sync_one_percent_of_packages uses one_percent when unthrottled' do
    @registry.stubs(:one_percent_of_packages_count).returns(300)
    scope = mock
    @registry.stubs(:pending_package_syncs).returns([0, 0])
    scope.expects(:limit).with(300).returns(stub(pluck: []))
    @registry.packages.stubs(:active).returns(stub(outdated: stub(order: scope)))
    @registry.sync_one_percent_of_packages
  end

  test 'historical sweeps skip archived and batch registries before inspecting queues' do
    Sidekiq::Queue.expects(:new).never
    { 'deno.land' => 'deno', 'conda.example.org' => 'conda' }.each do |host, ecosystem|
      registry = Registry.create!(name: host, url: "https://#{host}", ecosystem: ecosystem)
      registry.sync_one_percent_of_packages
    end
  end

  test 'historical refresh counts waiting syncs for this registry and stops at capacity' do
    Sidekiq::Queue.expects(:new).with('versions').never
    @registry.rate_limit = 1
    queued = stub(jid: 'recent', klass: 'SyncPackageWorker', args: [@registry.id, 'new-gem'])
    other = stub(klass: 'SyncPackageByIdWorker', args: [@registry.id + 1, 2])
    waiting = stub(jid: 'waiting', klass: 'SyncPackageByIdWorker', args: [@registry.id, 3], queue: 'low')
    scheduled = stub(jid: 'scheduled', klass: 'SyncPackageByIdWorker', args: [@registry.id, 4], queue: 'low', at: 1.second.from_now)
    release = stub(jid: 'release', klass: 'SyncPackageWorker', args: [@registry.id, 'foo'], at: 2.seconds.from_now)
    retrying = stub(jid: 'retry', klass: 'SyncPackageByIdWorker', args: [@registry.id, 5], queue: 'critical', at: 2.seconds.from_now)
    Sidekiq::Queue.stubs(:new).with('critical').returns([queued, other])
    Sidekiq::Queue.stubs(:new).with('low').returns([waiting])
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: [scheduled, scheduled, release]))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: [retrying, stub(at: 1.hour.from_now)]))
    3.times do |i|
      @registry.packages.create!(name: "gem-#{i}", ecosystem: 'rubygems', status: 'active', last_synced_at: 2.months.ago)
    end
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages(period: 5.seconds)
    assert_empty SyncPackageByIdWorker.jobs
    @registry.sync_one_percent_of_packages(period: 6.seconds)
    assert_equal 1, SyncPackageByIdWorker.jobs.size
  ensure
    SyncPackageByIdWorker.clear
  end

  test 'unthrottled historical syncs only deduct outstanding historical jobs' do
    @registry.stubs(:one_percent_of_packages_count).returns(2)
    release = stub(jid: 'release', klass: 'SyncPackageWorker', args: [@registry.id, 'foo'], at: 1.minute.from_now)
    waiting = stub(jid: 'waiting', klass: 'SyncPackageByIdWorker', args: [@registry.id, 3], queue: 'low')
    Sidekiq::Queue.stubs(:new).with('low').returns([waiting])
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: [release]))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: []))
    2.times { |i| @registry.packages.create!(name: "old-#{i}", ecosystem: 'rubygems', status: 'active', last_synced_at: 6.weeks.ago) }
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages
    assert_equal 1, SyncPackageByIdWorker.jobs.size
  ensure
    SyncPackageByIdWorker.clear
  end

  test 'sync_worst_one_percent skips when either queue is backed up' do
    Sidekiq::Queue.stubs(:new).with('critical').returns(stub(size: 20_000), stub(size: 0))
    Sidekiq::Queue.stubs(:new).with('low').returns(stub(size: 20_000))
    Registry.any_instance.expects(:sync_one_percent_of_packages).never
    Registry.sync_worst_one_percent
    Registry.sync_worst_one_percent
  end

  test 'keywords includes active packages and excludes inactive ones' do
    Rails.cache.delete("registries_keywords/#{@registry.id}")
    @registry.packages.create!(name: 'active-gem', ecosystem: @registry.ecosystem, status: 'active', keywords: ['audit-keyword'])
    @registry.packages.create!(name: 'removed-gem', ecosystem: @registry.ecosystem, status: 'removed', keywords: ['removed-keyword'])

    keywords = @registry.keywords.to_h { |keyword, count| [keyword, count.to_i] }

    assert_equal 1, keywords['audit-keyword']
    assert_nil keywords['removed-keyword']
  end

  def stub_go_subpackage(subpackage, module_path, versions)
    available_versions = (versions + ['v1.0.0']).uniq
    stub_request(:get, "https://pkg.go.dev/v1/module/#{subpackage}?licenses=true")
      .to_return(status: 400, body: Oj.dump(code: 400, message: "#{subpackage} is a package, not a module"))
    stub_request(:get, "https://pkg.go.dev/v1/package/#{subpackage}")
      .to_return(status: 200, body: Oj.dump(
        modulePath: module_path,
        version: versions.first,
        path: subpackage,
        synopsis: 'Package rand provides random number utilities.'
      ))
    stub_request(:get, "https://pkg.go.dev/v1/module/#{module_path}?licenses=true")
      .to_return(status: 200, body: Oj.dump(
        path: module_path,
        version: versions.first,
        repoUrl: 'https://github.com/aws/aws-sdk-go-v2',
        licenses: [{ types: ['Apache-2.0'] }]
      ))
    stub_request(:get, "https://pkg.go.dev/v1/versions/#{module_path}?limit=1000")
      .to_return(status: 200, body: Oj.dump(
        items: available_versions.map.with_index do |version, index|
          {
            modulePath: module_path,
            version: version,
            commitTime: (Time.utc(2026, 9, 9) - index.days).iso8601,
            retracted: false,
            deprecated: false
          }
        end
      ))
    versions.each do |version|
      stub_request(:get, "https://proxy.golang.org/cached-only/#{module_path}/@v/#{version}.mod")
        .to_return(status: 200, body: "module #{module_path}\n")
    end
  end


  def declaring_package(registry, name, repositories, dependencies, latest: true)
    package = registry.packages.create!(name: name, namespace: name.split(':').first, ecosystem: 'maven', metadata: { 'repositories' => repositories })
    version = package.versions.create!(number: '1.0', latest: latest, registry_id: registry.id)
    dependencies.each do |dependency|
      version.dependencies.create!(package_name: dependency, ecosystem: 'maven', requirements: '1.0', package_id: package.id)
    end
    package
  end

  test 'normalize_repository_url drops scheme, case and trailing slashes' do
    assert_equal 'packages.confluent.io/maven', Ecosystem::Base.normalize_repository_url(' HTTPS://Packages.Confluent.io/maven// ')
    assert_equal 'packages.confluent.io/maven', Ecosystem::Base.normalize_repository_url('http://packages.confluent.io/maven')
  end

  test 'unresolved_dependency_names keeps latest-version dependencies missing from every Maven registry' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    central.packages.create!(name: 'com.google.guava:guava', namespace: 'com.google.guava', ecosystem: 'maven')
    current = declaring_package(central, 'com.example:app', ['https://packages.confluent.io/maven/'],
                                ['io.confluent:kafka-avro-serializer', 'com.google.guava:guava', '${project.groupId}:core'])
    old = declaring_package(central, 'com.example:old', ['https://packages.confluent.io/maven/'], ['io.confluent:old-only'], latest: false)

    assert_equal ['io.confluent:kafka-avro-serializer'], Registry.unresolved_dependency_names('maven', [current.id, old.id])
  end

  test 'declared_dependency_names matches the declared URL however it is written' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    confluent = Registry.create!(name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven')
    declaring_package(central, 'com.example:app', ['http://Packages.Confluent.io/maven/'], ['io.confluent:kafka-avro-serializer'])
    declaring_package(central, 'com.example:other', ['https://repo.spring.io/release'], ['org.springframework:spring-unlisted'])

    assert_equal ['io.confluent:kafka-avro-serializer'], confluent.declared_dependency_names
  end

  test 'declared_dependency_names includes declarations from packages in non-Central registries' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    confluent = Registry.create!(name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven')
    osgeo = Registry.create!(name: 'repo.osgeo.org', url: 'https://repo.osgeo.org/repository/release', ecosystem: 'maven')
    declaring_package(confluent, 'io.confluent:geo-thing', ['https://repo.osgeo.org/repository/release/'], ['org.geotools:gt-main'])

    assert_equal ['org.geotools:gt-main'], osgeo.declared_dependency_names
  end

  test 'print_declared_repositories lists tracked registries and untracked repositories in separate sections' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    Registry.create!(name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven')
    declaring_package(central, 'com.example:app', ['https://packages.confluent.io/maven/', 'https://repo.osgeo.org/repository/release'],
                      ['io.confluent:kafka-avro-serializer', 'org.geotools:gt-main'])

    io = StringIO.new
    Registry.print_declared_repositories('maven', io: io)

    assert_equal [
      '=== tracked registries ===',
      "namespaces\tunresolved\tregistry\trepo",
      "1\t2\tpackages.confluent.io\tpackages.confluent.io/maven",
      '=== untracked repositories ===',
      "namespaces\tunresolved\trepo",
      "1\t2\trepo.osgeo.org/repository/release"
    ], io.string.lines.map(&:chomp)
  end

  test 'sync_declared_dependency_packages queues dependencies declared against the registry' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://repo1.maven.org/maven2', ecosystem: 'maven')
    confluent = Registry.create!(name: 'packages.confluent.io', url: 'https://packages.confluent.io/maven', ecosystem: 'maven')
    confluent.packages.create!(name: 'io.confluent:already-here', namespace: 'io.confluent', ecosystem: 'maven')
    declaring_package(central, 'com.example:app', ['https://packages.confluent.io/maven/'], ['io.confluent:kafka-avro-serializer', 'io.confluent:already-here'])

    confluent.expects(:sync_packages_spread_async).with(['io.confluent:kafka-avro-serializer'])
    assert_equal ['io.confluent:kafka-avro-serializer'], confluent.sync_declared_dependency_packages
  end

  test 'sync_declared_dependency_packages does nothing for ecosystems without declared repositories' do
    @registry.packages.create!(name: 'rails', ecosystem: 'rubygems', metadata: { 'repositories' => ['https://rubygems.org'] })
    @registry.expects(:sync_packages_async).never
    assert_equal [], @registry.sync_declared_dependency_packages
    assert_equal [], Registry.declared_repositories('rubygems')
  end

  test 'seed merges seeded metadata into existing metadata' do
    @registry.update!(metadata: { 'funded_packages_count' => 27, 'archetype_catalog' => false })
    Registry.seed(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems', metadata: { 'archetype_catalog' => true })

    assert_equal({ 'funded_packages_count' => 27, 'archetype_catalog' => true }, @registry.reload.metadata)
  end

  test 'seed creates a registry that does not exist yet' do
    registry = Registry.seed(name: 'repository.jboss.org', url: 'https://repository.jboss.org/nexus/content/repositories/releases', ecosystem: 'maven', metadata: { 'archetype_catalog' => true })

    assert registry.persisted?
    assert_equal({ 'archetype_catalog' => true }, registry.metadata)
  end

  test 'seed keeps rate_limit alongside existing metadata' do
    @registry.update!(metadata: { 'funded_packages_count' => 27, 'rate_limit' => 1 })
    Registry.seed(name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems', rate_limit: 2)

    assert_equal({ 'funded_packages_count' => 27, 'rate_limit' => 2 }, @registry.reload.metadata)
  end

  test 'seed sets rate_limit on a new registry' do
    registry = Registry.seed(name: 'repository.cloudera.com', url: 'https://repository.cloudera.com/repository/cloudera-repos', ecosystem: 'maven', rate_limit: 2)

    assert_equal 2, registry.reload.rate_limit
  end

  test 'declared_dependency_names matches packages that declare a registry alias' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://maven-central.storage-download.googleapis.com/maven2', ecosystem: 'maven',
                               metadata: { 'aliases' => ['https://repo.maven.apache.org/maven2', 'https://repo1.maven.org/maven2'] })
    declaring_package(central, 'com.example:app', ['https://repo.maven.apache.org/maven2/'], ['org.example:from-alias'])
    declaring_package(central, 'com.example:other', ['https://repo1.maven.org/maven2'], ['org.example:from-repo1'])

    assert_equal ['org.example:from-alias', 'org.example:from-repo1'], central.declared_dependency_names.sort
  end

  test 'print_declared_repositories lists aliases under their registry' do
    central = Registry.create!(name: 'repo1.maven.org', url: 'https://maven-central.storage-download.googleapis.com/maven2', ecosystem: 'maven',
                               metadata: { 'aliases' => ['https://repo.maven.apache.org/maven2'] })
    declaring_package(central, 'com.example:app', ['https://repo.maven.apache.org/maven2'], ['org.example:from-alias'])

    io = StringIO.new
    Registry.print_declared_repositories('maven', io: io)

    assert_equal [
      '=== tracked registries ===',
      "namespaces\tunresolved\tregistry\trepo",
      "1\t1\trepo1.maven.org\trepo.maven.apache.org/maven2",
      '=== untracked repositories ===',
      "namespaces\tunresolved\trepo"
    ], io.string.lines.map(&:chomp)
  end

  test 'sync_packages_spread_async schedules one budget per period instead of dropping the rest' do
    SyncPackageWorker.clear
    registry = Registry.create!(name: 'slow.example', url: 'https://slow.example', ecosystem: 'maven', rate_limit: 0.0025)
    freeze_time do
      registry.sync_packages_spread_async(%w[a b c d e])

      jobs = SyncPackageWorker.jobs
      assert_equal %w[a b c d e], jobs.map { |job| job['args'][1] }.sort
      offsets = jobs.map { |job| ((job['at'] || Time.now.to_f) - Time.now.to_f).round }.sort
      assert_equal [0, 0, 900, 900, 1800], offsets
    end
  end

  test 'sync_packages_spread_async queues everything at once without a rate limit' do
    SyncPackageWorker.clear
    @registry.sync_packages_spread_async(%w[a b c])
    assert_equal 3, SyncPackageWorker.jobs.size
    assert SyncPackageWorker.jobs.none? { |job| job['at'] }
  end
end
