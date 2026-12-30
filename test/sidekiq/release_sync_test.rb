require "test_helper"
require 'rake'

class ReleaseSyncTest < ActionDispatch::IntegrationTest
  setup do
    SyncPackageWorker.clear
    SyncPackageByIdWorker.clear
    @registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @published_at = 1.hour.ago.change(usec: 0)
    @package = @registry.packages.create!(name: 'lazy_static', ecosystem: 'cargo', status: 'active', last_synced_at: 2.hours.ago,
      latest_release_number: '1.5.0', latest_release_published_at: 1.year.ago)
    @package.versions.create!(number: '1.5.0', published_at: 1.year.ago, latest: true)
    @metadata = {
      versions: [
        { num: '1.5.1', created_at: @published_at.iso8601, yanked: false, license: 'MIT' },
        { num: '1.5.0', created_at: 1.year.ago.iso8601, yanked: false, license: 'MIT' }
      ],
      meta: { total: 2, next_page: nil }
    }
    stub_request(:get, 'https://crates.io/api/v1/crates/lazy_static?include=keywords,categories')
      .to_return(status: 200, body: { crate: { id: 'lazy_static', keywords: [], downloads: 100 }, versions: nil }.to_json, headers: { content_type: 'application/json' })
    stub_request(:get, 'https://crates.io/api/v1/crates/lazy_static/versions?per_page=100&sort=date')
      .to_return(status: 200, body: @metadata.to_json, headers: { content_type: 'application/json' })
    Ecosystem::Cargo.any_instance.stubs(:sleep)
    stub_request(:get, %r{https://crates.io/api/v1/crates/lazy_static/1\.5\.[01]/dependencies})
      .to_return(status: 200, body: { dependencies: [] }.to_json, headers: { content_type: 'application/json' })
  end

  teardown do
    SyncPackageWorker.clear
    SyncPackageByIdWorker.clear
  end

  test 'authenticated npm changes coalesce and import a release during the popular package cooldown' do
    previous = ENV['NPM_UPDATE_STREAM_TOKEN']
    ENV['NPM_UPDATE_STREAM_TOKEN'] = 'stream-secret'
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'node-forge', ecosystem: 'npm', last_synced_at: 2.hours.ago,
      rankings: { average: 0.47 }, latest_release_number: '1.5.0')
    package.versions.create!(number: '1.5.0', latest: true, published_at: 1.day.ago)
    path = ping_api_v1_registry_package_path(registry_id: registry.name, id: package.name)
    headers = { 'User-Agent' => 'npm.ecosyste.ms', 'X-Npm-Update-Token' => 'stream-secret' }

    2.times do
      get path, headers: headers
      assert_response :success
      assert_equal 'pong', response.parsed_body['message']
    end
    assert_empty SyncPackageByIdWorker.jobs
    assert_equal 1, SyncPackageWorker.jobs.size
    job = SyncPackageWorker.jobs.first
    assert_in_delta 1.minute.from_now.to_f, job['at'], 2

    stub_request(:get, 'https://registry.npmjs.org/node-forge').to_return(body: {
      '_id' => package.name, 'dist-tags' => { latest: '1.6.0' },
      versions: { '1.5.0' => { version: '1.5.0' }, '1.6.0' => { version: '1.6.0', license: 'MIT' } },
      time: { '1.5.0' => 1.day.ago.iso8601, '1.6.0' => 3.seconds.ago.iso8601 }
    }.to_json)
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/node-forge')
      .to_return(body: { downloads: 100 }.to_json)
    SyncPackageWorker.new.perform(*job['args'])
    assert_equal '1.6.0', package.reload.latest_release_number
    assert_equal ['1.6.0'], package.versions.where(latest: true).pluck(:number)
  ensure
    ENV['NPM_UPDATE_STREAM_TOKEN'] = previous
  end

  test 'only the configured npm stream can request a refresh inside the cooldown' do
    previous = ENV['NPM_UPDATE_STREAM_TOKEN']
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: '@scope/pkg', ecosystem: 'npm', last_synced_at: 2.minutes.ago)
    path = ping_api_v1_registry_package_path(registry_id: registry.name, id: package.name)
    headers = { 'User-Agent' => 'npm.ecosyste.ms', 'X-Npm-Update-Token' => 'stream-secret' }
    ENV.delete('NPM_UPDATE_STREAM_TOKEN')
    get path, headers: headers
    ENV['NPM_UPDATE_STREAM_TOKEN'] = 'stream-secret'
    get path, headers: { 'User-Agent' => 'npm.ecosyste.ms' }
    get path, headers: headers.merge('X-Npm-Update-Token' => 'wrong')
    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name), headers: headers
    assert_empty SyncPackageWorker.jobs
    assert_empty SyncPackageByIdWorker.jobs

    get path, headers: headers
    assert_response :success
    assert_equal 1, SyncPackageWorker.jobs.size
    assert_in_delta (package.last_synced_at + 10.minutes).to_f, SyncPackageWorker.jobs.first['at'], 1
  ensure
    ENV['NPM_UPDATE_STREAM_TOKEN'] = previous
  end

  test 'recent update polling imports a release within a day of the previous sync' do
    @registry.packages.create!(name: 'recently_synced', ecosystem: 'cargo', last_synced_at: 5.minutes.ago)
    stub_crates(1, %w[lazy_static recently_synced])

    Registry.sync_all_recently_updated_packages_async

    assert_equal 2, SyncPackageWorker.jobs.size
    args = SyncPackageWorker.jobs.find { |job| job['args'][1] == 'lazy_static' }['args']
    assert_equal [@registry.id, 'lazy_static'], args.first(2)
    UpdateDetailsWorker.expects(:perform_async).never
    SyncPackageWorker.new.perform(*args)

    assert_latest_release '1.5.1', @published_at
    assert_equal 2, @package.versions_count
    assert_operator @package.last_synced_at, :>, 1.minute.ago
  end

  test 'a status check leaves an overdue release sync eligible' do
    @package.update!(last_synced_at: 6.weeks.ago)
    synced_at = @package.reload.last_synced_at
    CheckPackageStatusWorker.new.perform(@registry.id, @package.id)
    assert_equal synced_at, @package.reload.last_synced_at
    assert_not_nil @package.last_status_checked_at

    @package.sync_async
    SyncPackageByIdWorker.new.perform(*SyncPackageByIdWorker.jobs.fetch(0)['args'])
    assert_latest_release '1.5.1', @published_at
  end

  test 'an unsuccessful release import backs off when the crate still exists' do
    @package.update!(last_synced_at: 6.weeks.ago)
    stub_request(:get, 'https://crates.io/api/v1/crates/lazy_static/versions?per_page=100&sort=date')
      .to_return(body: { versions: [] }.to_json)

    SyncPackageByIdWorker.new.perform(@registry.id, @package.id)

    assert_nil @package.reload.status
    assert_equal ['1.5.0'], @package.versions.pluck(:number)
    assert_operator @package.last_status_checked_at, :>, 1.minute.ago
    refute Package.active.outdated.exists?(@package.id)
    @package.sync_async
    assert_empty SyncPackageByIdWorker.jobs
    travel 25.hours do
      @package.sync_async
      assert_equal [@registry.id, @package.id], SyncPackageByIdWorker.jobs.sole['args']
    end
  end

  test 'a deferred sync by id keeps the original deadline without checking status' do
    deadline = @package.next_sync_at
    SyncPackageByIdWorker.new.perform(@registry.id, @package.id)
    assert_nil @package.reload.last_status_checked_at
    assert_in_delta deadline.to_f, @package.next_sync_at.to_f, 0.001
    job = SyncPackageWorker.jobs.fetch(0)
    assert_in_delta deadline.to_f, job['at'], 1

    travel_to deadline + 1.second do
      SyncPackageWorker.new.perform(*job['args'])
      assert_latest_release '1.5.1', @published_at
    end
  end

  test 'ordinary syncs still defer packages synced within a day' do
    SyncPackageWorker.new.perform(@registry.id, @package.name)

    assert_equal ['1.5.0'], @package.versions.pluck(:number)
    assert_equal '1.5.0', @package.reload.latest_release_number
    assert_equal 1, SyncPackageWorker.jobs.size
    assert_in_delta @package.last_synced_at.to_f + 1.day, SyncPackageWorker.jobs.first['at'], 1
  end

  test 'ping imports a release for a top one percent package after twelve hours' do
    @package.update!(rankings: { average: 0.5 }, last_synced_at: 13.hours.ago)

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)

    assert_response :success
    assert_equal 1, SyncPackageByIdWorker.jobs.size
    SyncPackageByIdWorker.new.perform(*SyncPackageByIdWorker.jobs.first['args'])
    assert_latest_release '1.5.1', @published_at
  end

  test 'ping retains the daily cooldown outside the top one percent and without a ranking' do
    [{ average: 1 }, {}, { average: nil }].each do |rankings|
      @package.update!(rankings: rankings, last_synced_at: 13.hours.ago)

      get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)

      assert_response :success
      assert_empty SyncPackageByIdWorker.jobs
    end
  end

  test 'popular packages inside the cooldown are deferred until twelve hours after the last sync' do
    @package.update!(rankings: { average: 0.5 }, last_synced_at: 11.hours.ago)

    get ping_api_v1_registry_package_path(registry_id: @registry.name, id: @package.name)
    assert_response :success
    assert_empty SyncPackageByIdWorker.jobs
    SyncPackageWorker.new.perform(@registry.id, @package.name)

    assert_equal '1.5.0', @package.reload.latest_release_number
    assert_equal 1, SyncPackageWorker.jobs.size
    assert_in_delta @package.last_synced_at.to_f + 12.hours, SyncPackageWorker.jobs.first['at'], 1
  end

  test 'the popular package sweep passes rankings through to the cooldown check' do
    @package.update!(rankings: { average: 0.5 }, last_synced_at: 13.hours.ago)
    @registry.packages.create!(name: 'less-popular', ecosystem: 'cargo', status: 'active', rankings: { average: 1.5 }, last_synced_at: 13.hours.ago)

    invoke_task('packages:sync_least_recent_top')

    assert_equal [[@registry.id, @package.id]], SyncPackageByIdWorker.jobs.map { |job| job['args'] }
    SyncPackageByIdWorker.new.perform(*SyncPackageByIdWorker.jobs.first['args'])
    assert_latest_release '1.5.1', @published_at
  end

  test 'polling retains one deferred refresh after a release leaves the feed' do
    freeze_time do
      @package.update!(last_synced_at: 5.minutes.ago)
      stub_crates(1, %w[lazy_static])

      2.times { invoke_task('packages:sync_recent') }

      assert_equal 1, SyncPackageWorker.jobs.size
      job = SyncPackageWorker.jobs.first
      assert_equal [@registry.id, @package.name, true, 1.minute.ago.utc.iso8601(9)], job['args']
      assert_in_delta 5.minutes.from_now.to_f, job['at'], 1

      stub_crates(1, [])
      travel 6.minutes
      invoke_task('packages:sync_recent')
      assert_equal 1, SyncPackageWorker.jobs.size
      SyncPackageWorker.new.perform(*job['args'])

      assert_latest_release '1.5.1', @published_at
    end
  end

  def stub_crates(page, names, updated_at: 1.minute.ago, more: false, total: 101)
    crates = names.map { |name| { name: name, updated_at: updated_at.iso8601(6) } }
    stub_request(:get, "https://crates.io/api/v1/crates?sort=recent-updates&per_page=100&page=#{page}")
      .to_return(body: { crates: crates, meta: { total: total, next_page: more ? "?page=#{page + 1}" : nil } }.to_json)
  end

  test 'Cargo keeps the cursor when a deletion shifts a page boundary' do
    stub_crates(1, %w[first], updated_at: 5.minutes.ago)
    @registry.sync_recently_updated_packages_async
    cursor = @registry.reload.metadata.fetch('cargo_changes_cursor')
    stub_crates(1, %w[second], more: true)
    stub_crates(2, [], total: 100)
    assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
    assert_equal cursor, @registry.reload.metadata.fetch('cargo_changes_cursor')
  end

  test 'two Cargo releases keep distinct job locks while a duplicate poll queues nothing' do
    [5.minutes.ago, 1.minute.ago].each do |time|
      stub_crates(1, %w[lazy_static], updated_at: time)
      2.times { @registry.sync_recently_updated_packages_async }
    end
    jobs = SyncPackageWorker.jobs
    assert_equal 2, jobs.size
    assert_equal 2, jobs.pluck('args').uniq.size
  end

  test 'a reduced rate limit during discovery leaves the next name for the next poll' do
    @registry.update!(rate_limit: 1)
    time = 1.second.ago
    @registry.ecosystem_instance.define_singleton_method(:recent_changes_since) do |_since|
      Registry.find(@registry.id).update!(rate_limit: 0.5)
      [[time, 'first'], [time, 'second']]
    end
    @registry.sync_recently_updated_packages_async(period: 2.seconds)
    assert_equal ['first'], SyncPackageWorker.jobs.map { |job| job['args'][1] }
    @registry.sync_recently_updated_packages_async(period: 2.seconds)
    assert_equal %w[first second], SyncPackageWorker.jobs.map { |job| job['args'][1] }
  end

  test 'Cargo retries a failed second page even after a missed polling interval' do
    names = 100.times.map { |i| "crate-#{i}" }
    stub_crates(1, names, more: true)
    stub_request(:get, 'https://crates.io/api/v1/crates?sort=recent-updates&per_page=100&page=2')
      .to_return(status: 503, body: '{}')
    assert_raises(KeyError) { @registry.sync_recently_updated_packages_async }
    assert_empty SyncPackageWorker.jobs

    stub_crates(2, %w[lazy_static], updated_at: 10.minutes.ago)
    travel 30.minutes do
      2.times { invoke_task('packages:sync_recent') }
      assert_equal ['lazy_static', *names.sort], SyncPackageWorker.jobs.map { |job| job['args'][1] }
    end
  end

  test 'NuGet catches up across catalog pages and a budget split inside a commit' do
    registry = Registry.create!(name: 'nuget.org', url: 'https://www.nuget.org', ecosystem: 'nuget', rate_limit: 1)
    base = 'https://api.nuget.org/v3/catalog0'
    pages = [1, 2, 3].map do |i|
      time = (1.second.ago + i / 1000.0).iso8601(7)
      names = [%w[Sequrus SEQURUS], %w[Lib2], %w[Lib3 Zed]][i - 1]
      items = names.map { |name| { 'nuget:id' => name, 'nuget:version' => '1.0.0', '@type' => 'nuget:PackageDetails', commitTimeStamp: time } }
      url = "#{base}/page#{i}.json"
      stub_request(:get, url).to_return(body: { commitTimeStamp: time, items: items }.to_json)
      { '@id' => url, commitTimeStamp: time }
    end
    pages << { '@id' => "#{base}/old.json", commitTimeStamp: 1.hour.ago.iso8601 }
    stub_request(:get, "#{base}/index.json").to_return(body: { items: pages }.to_json)

    registry.sync_recently_updated_packages_async(period: 3.seconds)
    assert_equal %w[sequrus lib2 lib3], SyncPackageWorker.jobs.map { |job| job['args'][1] }
    travel 30.minutes do
      2.times { registry.sync_recently_updated_packages_async(period: 3.seconds) }
      assert_equal %w[sequrus lib2 lib3 zed].map { |name| [registry.id, name, true] }, SyncPackageWorker.jobs.map { |job| job['args'].first(3) }
    end
  end

  test 'NuGet retries absent and incomplete registration before importing all announced versions' do
    registry = Registry.create!(name: 'nuget.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    base = 'https://api.nuget.org/v3/catalog0'
    time = 1.minute.ago.utc
    events = [['1.0.0', 'PackageDetails'], ['1.0.1-RC', 'PackageDetails'], ['1.0.2', 'PackageDetails'], ['1.0.0', 'PackageDelete']]
    items = events.each_with_index.map do |(version, type), index|
      { 'nuget:id' => 'Example', 'nuget:version' => version, '@type' => "nuget:#{type}", commitTimeStamp: (time + index).iso8601 }
    end
    page = { '@id' => "#{base}/page1.json", commitTimeStamp: items.last[:commitTimeStamp] }
    stub_request(:get, "#{base}/index.json").to_return(body: { items: [page] }.to_json)
    stub_request(:get, page['@id']).to_return(body: page.merge(items: items).to_json)
    registration = 'https://api.nuget.org/v3/registration5-gz-semver2/example/index.json'
    entries = %w[1.0.1-rc 1.0.2].map do |version|
      { catalogEntry: { id: 'Example', version: version, published: time.iso8601, listed: true, dependencyGroups: [] } }
    end
    stub_request(:get, registration).to_return({ status: 404 },
      { body: { items: [{ items: entries.last(1) }] }.to_json },
      { body: { items: [{ items: entries }] }.to_json })
    stub_request(:get, 'https://azuresearch-usnc.nuget.org/query?q=packageid:example').to_return(body: '{"data":[]}')
    stub_request(:get, %r{\Ahttps://api\.nuget\.org/v3-flatcontainer/example/}).to_return(status: 404)

    2.times { registry.sync_recently_updated_packages_async }
    assert_equal 1, SyncPackageWorker.jobs.size
    2.times do
      SyncPackageWorker.perform_one
      assert_equal 1, SyncPackageWorker.jobs.size
      assert_not registry.packages.exists?(name: 'example')
    end
    SyncPackageWorker.perform_one
    assert_empty SyncPackageWorker.jobs
    assert_equal %w[1.0.1-rc 1.0.2], registry.packages.find_by!(name: 'example').versions.order(:number).pluck(:number)
    assert_requested :get, registration, times: 3
  end

  test 'NuGet stops retrying when a catalog release never appears' do
    registry = Registry.create!(name: 'nuget.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    stub_request(:get, 'https://api.nuget.org/v3/registration5-gz-semver2/example/index.json').to_return(status: 404)
    stub_request(:get, 'https://azuresearch-usnc.nuget.org/query?q=packageid:example').to_return(body: '{"data":[]}')
    SyncPackageWorker.perform_async(registry.id, 'example', true, Time.current.iso8601, ['1.0.0'])

    [2, 5, 15].each do |minutes|
      SyncPackageWorker.perform_one
      assert_in_delta minutes.minutes.from_now.to_f, SyncPackageWorker.jobs.fetch(0).fetch('at'), 2
    end
    SyncPackageWorker.perform_one
    assert_empty SyncPackageWorker.jobs
    assert_not registry.packages.exists?(name: 'example')
  end

  def invoke_task(name)
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task[name].reenable
    Rake::Task[name].invoke
  ensure
    Rake::Task[name].reenable
  end

  test 'version update worker refreshes latest fields after importing a release' do
    UpdateDetailsWorker.expects(:perform_async).never

    UpdateVersionsWorker.new.perform(@package.id)

    assert_latest_release '1.5.1', @published_at
    assert_equal 2, @package.versions_count
    assert_not_nil @package.versions_updated_at
  end

  test 'version update worker replaces a latest release that has been yanked' do
    @package.versions.update_all(latest: false)
    @package.versions.create!(number: '1.5.1', published_at: @published_at, latest: true)
    @package.update!(latest_release_number: '1.5.1', latest_release_published_at: @published_at)
    @metadata[:versions].first[:yanked] = true
    stub_request(:get, 'https://crates.io/api/v1/crates/lazy_static/versions?per_page=100&sort=date')
      .to_return(status: 200, body: @metadata.to_json, headers: { content_type: 'application/json' })

    UpdateVersionsWorker.new.perform(@package.id)

    assert_latest_release '1.5.0', Time.iso8601(@metadata[:versions].last[:created_at])
    assert_equal 'yanked', @package.versions.find_by!(number: '1.5.1').status
  end

  test 'version update worker refreshes npm dist-tags before selecting the latest release' do
    registry = Registry.create!(name: 'registry.npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    funding = { 'url' => 'https://example.com/funding' }
    package = registry.packages.create!(name: 'fresh', ecosystem: 'npm',
      metadata: { 'dist-tags' => { 'latest' => '1.0.0' }, 'funding' => funding },
      latest_release_number: '1.0.0', latest_release_published_at: 1.year.ago)
    package.versions.create!(number: '1.0.0', published_at: 1.year.ago, latest: true)
    metadata = {
      '_id' => 'fresh',
      'versions' => {
        '1.0.0' => { 'name' => 'fresh', 'version' => '1.0.0', 'license' => 'MIT' },
        '2.0.0' => { 'name' => 'fresh', 'version' => '2.0.0', 'license' => 'MIT' }
      },
      'time' => { '1.0.0' => 1.year.ago.iso8601, '2.0.0' => @published_at.iso8601 }
    }
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/fresh')
      .to_return(status: 200, body: { downloads: 100 }.to_json)

    ['2.0.0', '1.0.0', nil].each do |tag|
      metadata['dist-tags'] = tag ? { 'latest' => tag } : nil
      stub_request(:get, 'https://registry.npmjs.org/fresh')
        .to_return(status: 200, body: metadata.to_json)

      UpdateVersionsWorker.new.perform(package.id)

      package.reload
      expected_latest = tag || '2.0.0'
      assert_equal expected_latest, package.latest_release_number
      assert_equal Time.iso8601(metadata['time'][expected_latest]), package.latest_release_published_at
      assert_equal [expected_latest], package.versions.where(latest: true).pluck(:number)
      assert_equal metadata['dist-tags'] || {}, package.metadata['dist-tags'] || {}
      assert_equal funding, package.metadata['funding']
      assert_equal 2, package.versions_count
    end
  end

  def assert_latest_release(number, published_at)
    @package.reload
    assert_equal number, @package.latest_release_number
    assert_equal published_at, @package.latest_release_published_at
    assert_equal [number], @package.versions.where(latest: true).pluck(:number)
  end
end
