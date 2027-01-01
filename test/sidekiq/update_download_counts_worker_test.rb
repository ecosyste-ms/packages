require "test_helper"
require 'rake'

class UpdateDownloadCountsWorkerTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('packages:update_download_counts')
    @registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    @base = 'https://api.npmjs.org/downloads/point/last-month'
    @keys = %w[api.npmjs.org registry.npmjs.org].map { |host| "packages:test:npm:#{host}:cooldown" }
    REDIS.del(*@keys)
    Registry.reset_throttle_cache
    UpdateDownloadCountsWorker.clear
  end

  teardown do
    REDIS.del(*@keys)
    Registry.reset_throttle_cache
    UpdateDownloadCountsWorker.clear
  end

  def package(name, **attrs)
    @registry.packages.create!(name: name, ecosystem: 'npm', **attrs)
  end

  def stub_download_queue(*sizes)
    queue = stub
    queue.stubs(:size).returns(*sizes)
    Sidekiq::Queue.stubs(:new).with('npm_downloads').returns(queue)
  end

  test 'cursor refresh separates scoped packages, skips fresh and removed names and wraps' do
    stub_download_queue(0)
    a = package('aaa', downloads: 42, updated_at: 1.week.ago)
    b = package('bbb', downloads: 50)
    scoped = package('@scope/pkg')
    package('fresh', downloads_updated_at: Time.current)
    package('gone', status: 'removed')
    package('withdrawn', status: 'unpublished')
    stub_request(:get, "#{@base}/aaa,bbb").to_return(body: '{"aaa":{"downloads":0},"bbb":null}')
    stub_request(:get, "#{@base}/%40scope/pkg").to_return(body: '{"downloads":7}')
    task = Rake::Task['packages:update_download_counts']
    task.execute
    assert_equal 2, UpdateDownloadCountsWorker.jobs.size
    UpdateDownloadCountsWorker.drain
    assert_includes @registry.packages.updated_after(1.day.ago), a
    assert_equal 0, a.reload.downloads
    assert_not_nil a.downloads_updated_at
    assert_equal 50, b.reload.downloads
    assert_nil b.downloads_updated_at
    assert_equal 7, scoped.reload.downloads
    last_due = @registry.packages.where(id: [a.id, b.id, scoped.id]).order(name: :desc).pick(:name)
    assert_equal last_due, @registry.reload.metadata['download_counts_cursor']
    task.execute
    assert_equal '', @registry.reload.metadata['download_counts_cursor']
  end

  test 'cursor waits for a full batch to drain and resumes after its saved name' do
    %w[aaa bbb ccc].each { |name| package(name) }
    @registry.update!(downloads_rate_limit: 0.25)
    @registry.merge_metadata_key('download_counts_cursor', 'bbb')
    stub_download_queue(100, 99)
    task = Rake::Task['packages:update_download_counts']
    task.execute
    assert_empty UpdateDownloadCountsWorker.jobs
    assert_equal 'bbb', @registry.reload.metadata['download_counts_cursor']

    task.execute
    job = UpdateDownloadCountsWorker.jobs.sole
    assert_equal 'npm_downloads', job['queue']
    assert_equal [@registry.id, ['ccc']], job['args']
    assert_equal 'ccc', @registry.reload.metadata['download_counts_cursor']
  end

  test 'throttled downloads already in low move to the downloads queue with the original job' do
    UpdateDownloadCountsWorker.set(queue: 'low').perform_async(@registry.id, ['aaa'])
    payload = Sidekiq.dump_json(UpdateDownloadCountsWorker.jobs.sole)
    work = Struct.new(:queue, :job).new('queue:low', payload)
    redis = mock
    redis.expects(:lpush).with('queue:npm_downloads', payload)
    Sidekiq.stubs(:redis).yields(redis)

    Sidekiq::Throttled.requeue_throttled(work)
  ensure
    Sidekiq.unstub(:redis)
  end

  test 'daily refresh combines both rankings and critical packages before batching' do
    stub_download_queue(500)
    package('popular', downloads: 500, status: 'deprecated')
    package('withdrawn', downloads: 700, critical: true, status: 'unpublished')
    package('widely-used', dependent_repos_count: 500)
    package('overlap', downloads: 400, dependent_repos_count: 400, critical: true)
    package('@scope/critical', critical: true)
    package('fresh', downloads: 300, dependent_repos_count: 300, downloads_updated_at: Time.current)
    package('fresh-critical', critical: true, downloads_updated_at: Time.current)
    package('below-cutoff', downloads: 200, dependent_repos_count: 200)
    package('removed', downloads: 600, dependent_repos_count: 600, critical: true, status: 'removed')

    stub_const(Registry, :DAILY_DOWNLOAD_RANK_LIMIT, 3) do
      Rake::Task['packages:update_top_download_counts'].execute
    end

    names = UpdateDownloadCountsWorker.jobs.flat_map { |job| job['args'].last }
    assert_equal %w[@scope/critical overlap popular widely-used], names.sort
  end

  test 'top refresh rechecks freshness at execution and leaves the cursor alone' do
    stub_download_queue(500)
    a = package('aaa', downloads: 50)
    b = package('bbb', downloads: 30, status: 'deprecated')
    withdrawn = package('withdrawn', downloads: 40)
    Rake::Task['packages:update_top_download_counts'].execute
    withdrawn.update!(status: 'unpublished')
    a.update_column(:downloads_updated_at, Time.current)
    stub_request(:get, "#{@base}/bbb").to_return(body: '{"downloads":100}')
    UpdateDownloadCountsWorker.drain
    assert_equal 100, b.reload.downloads
    assert_nil @registry.reload.metadata.to_h['download_counts_cursor']
  end

  test 'schedules at most 128 names per request with a separate download throttle' do
    names = (1..129).map { |i| "pkg#{i}" }
    UpdateDownloadCountsWorker.enqueue_batches(@registry.id, names)
    jobs = UpdateDownloadCountsWorker.jobs
    assert_equal [names.first(128), ['pkg129']], jobs.map { |job| job['args'].last }
    assert_in_delta 2, jobs.last.fetch('at') - jobs.first.fetch('at'), 0.01
    refute_same Sidekiq::Throttled::Registry.get(:registry_host),
                Sidekiq::Throttled::Registry.get('UpdateDownloadCountsWorker')
  end

  test 'the top refresh spaces jobs using the configured downloads rate' do
    @registry.update!(rate_limit: 10, downloads_rate_limit: 0.25)
    %w[@one/a @two/b].each { |name| package(name, downloads: 50) }
    Rake::Task['packages:update_top_download_counts'].execute
    jobs = UpdateDownloadCountsWorker.jobs
    assert_in_delta 4, jobs.last.fetch('at') - jobs.first.fetch('at'), 0.01
  end

  test 'a transient failure preserves the old count and leaves the package due' do
    a = package('aaa', downloads: 42)
    stub_request(:get, "#{@base}/aaa").to_return(status: 503)
    assert_raises(Faraday::ServerError) { UpdateDownloadCountsWorker.new.perform(@registry.id, [a.name]) }
    assert_equal 42, a.reload.downloads
    assert_nil a.downloads_updated_at
  end

  test 'a download cooldown is shared across workers without blocking registry sync' do
    a = package('aaa', downloads: 42)
    stub_request(:get, "#{@base}/aaa").to_return(status: 429, headers: { 'Retry-After' => '120' })
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    2.times do
      error = assert_raises(Ecosystem::Npm::RateLimited) { UpdateDownloadCountsWorker.new.perform(@registry.id, ['aaa']) }
      assert_includes ignored, error.class.name
      assert_in_delta 120, error.delay, 2
    end
    assert_requested :get, "#{@base}/aaa", times: 1
    assert_nil a.reload.downloads_updated_at
    assert_equal 42, a.downloads
    stub_request(:get, 'https://registry.npmjs.org/base62').to_return(body: file_fixture('npm/base62'))
    assert_equal 'base62', @registry.ecosystem_instance.package_metadata('base62')[:name]
  end

  test 'registry 429 pauses both sync workers without updating package status' do
    a = package('aaa')
    stub_request(:get, 'https://registry.npmjs.org/aaa').to_return(status: 429, headers: { 'Retry-After' => 2.minutes.from_now.httpdate })
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_sync_duration_ms' }
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
      { ecosystem: 'npm', source: 'by_name', outcome: 'rate_limited' })
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
      { ecosystem: 'npm', source: 'by_id', outcome: 'deferred' })
    error = assert_raises(Ecosystem::Npm::RateLimited) { SyncPackageWorker.new.perform(@registry.id, a.name) }
    assert_in_delta 120, error.delay, 2
    assert_raises(Ecosystem::Npm::RateLimited) { SyncPackageByIdWorker.new.perform(@registry.id, a.id) }
    assert_requested :get, 'https://registry.npmjs.org/aaa', times: 1
    assert_operator SyncPackageWorker.sidekiq_retry_in_block.call(0, error), :>=, error.delay
    assert_nil a.reload.last_synced_at
    stub_request(:get, "#{@base}/aaa").to_return(body: '{"downloads":8}')
    UpdateDownloadCountsWorker.new.perform(@registry.id, [a.name])
    assert_equal 8, a.reload.downloads
  end

  test 'cursor stops at its request budget and resumes after the last scheduled name' do
    stub_download_queue(0)
    %w[@a/one @b/two @c/three @d/four].each { |name| package(name) }
    ordered = @registry.packages.order(:name).pluck(:name)
    @registry.update!(downloads_rate_limit: 0.005)
    2.times { Rake::Task['packages:update_download_counts'].execute }
    assert_equal ordered, UpdateDownloadCountsWorker.jobs.flat_map { |job| job['args'].last }
  end

  test 'one request covers several unscoped packages' do
    stub_download_queue(0)
    %w[first second third].each { |name| package(name) }
    @registry.update!(downloads_rate_limit: 0.0025)
    Rake::Task['packages:update_download_counts'].execute
    assert_equal %w[first second third], UpdateDownloadCountsWorker.jobs.sole['args'].last
  end

  test 'new npm packages get a first count without waiting for the cursor' do
    stub_request(:get, 'https://registry.npmjs.org/base62').to_return(body: file_fixture('npm/base62'))
    2.times { SyncPackageWorker.new.perform(@registry.id, 'base62', true) }
    assert_equal [@registry.id, ['base62']], UpdateDownloadCountsWorker.jobs.sole['args']
    assert_equal 'npm_downloads', UpdateDownloadCountsWorker.jobs.sole['queue']
  end

  test 'the manual missing counts task skips npm' do
    a = package('aaa', status: 'active', last_synced_at: 3.days.ago)
    Rake::Task['packages:sync_download_counts'].execute
    refute_includes SyncPackageByIdWorker.jobs.pluck('args'), [@registry.id, a.id]
  end

  test 'a rejected batch splits into independently throttled jobs' do
    a = package('aaa', downloads: 50)
    b = package('bbb', downloads: 42, updated_at: 1.week.ago)
    previous = b.reload.updated_at
    stub_request(:get, "#{@base}/aaa,bbb").to_return(status: 400)
    stub_request(:get, "#{@base}/aaa").to_return(status: 404)
    stub_request(:get, "#{@base}/bbb").to_return(body: '{"downloads":42}')
    UpdateDownloadCountsWorker.new.perform(@registry.id, %w[aaa bbb])
    assert_equal 2, UpdateDownloadCountsWorker.jobs.size
    UpdateDownloadCountsWorker.drain
    assert_equal 50, a.reload.downloads
    assert_nil a.downloads_updated_at
    assert_not_nil b.reload.downloads_updated_at
    assert_equal previous, b.updated_at
  end

  test 'a local cooldown reschedules the same job without spending retries' do
    package('aaa')
    REDIS.set(@keys.first, 1, ex: 90)
    worker = UpdateDownloadCountsWorker
    jid = worker.perform_async(@registry.id, ['aaa'])
    worker.jobs.sole['retry_count'] = 2
    Sidekiq::Testing.server_middleware { |chain| chain.add RegistryDeferral }
    started = Time.now.to_f
    worker.perform_one
    job = worker.jobs.sole
    assert_equal jid, job['jid']
    assert_equal 2, job['retry_count']
    assert_operator job.fetch('at'), :>=, started + 89
  ensure
    Sidekiq::Testing.server_middleware { |chain| chain.remove RegistryDeferral }
  end

  test 'a status check respects the registry cooldown and preserves the package status' do
    a = package('aaa', status: 'active')
    stub_request(:get, 'https://registry.npmjs.org/aaa').to_return(status: 429)
    worker = CheckPackageStatusWorker.new
    error = assert_raises(Ecosystem::Npm::RateLimited) { worker.perform(@registry.id, a.id) }
    assert_equal 60, error.delay
    assert_raises(Ecosystem::Npm::Deferred) { worker.perform(@registry.id, a.id) }
    assert_requested :get, 'https://registry.npmjs.org/aaa', times: 1
    assert_equal 'active', a.reload[:status]
  end

  test 'a late response cannot shorten a concurrent cooldown' do
    package('aaa')
    stub_request(:get, "#{@base}/aaa").to_return do
      REDIS.set(@keys.first, 1, ex: 300)
      { status: 429, headers: { 'Retry-After' => '10' } }
    end
    error = assert_raises(Ecosystem::Npm::RateLimited) { UpdateDownloadCountsWorker.new.perform(@registry.id, ['aaa']) }
    assert_in_delta 300, error.delay, 2
    assert_in_delta 300, REDIS.ttl(@keys.first), 2
  end

  test 'invalid and excessive delays are bounded' do
    package('aaa')
    ['0', 'unknown', 1.hour.ago.httpdate, '999999999'].each do |value|
      REDIS.del(@keys.first)
      stub_request(:get, "#{@base}/aaa").to_return(status: 429, headers: { 'Retry-After' => value })
      error = assert_raises(Ecosystem::Npm::RateLimited) { UpdateDownloadCountsWorker.new.perform(@registry.id, ['aaa']) }
      assert_equal(value == '999999999' ? 86400 : 60, error.delay)
    end
  end

  test 'a non-object response leaves counts and freshness unchanged' do
    a = package('aaa', downloads: 9)
    package('bbb')
    stub_request(:get, "#{@base}/aaa,bbb").to_return(body: 'null')
    UpdateDownloadCountsWorker.new.perform(@registry.id, %w[aaa bbb])
    assert_equal 9, a.reload.downloads
    assert_nil a.downloads_updated_at
  end

  test 'a cooldown set during a timeout prevents a second HTTP attempt' do
    package('aaa')
    stub_request(:get, "#{@base}/aaa").to_return do
      REDIS.set(@keys.first, 1, ex: 120)
      raise Faraday::TimeoutError
    end
    assert_raises(Ecosystem::Npm::Deferred) { UpdateDownloadCountsWorker.new.perform(@registry.id, ['aaa']) }
    assert_requested :get, "#{@base}/aaa", times: 1
  end

  test 'changed counts refresh shared maintainers across their whole portfolio and skip hidden ones' do
    a = package('aaa', downloads: 42)
    b = package('bbb', downloads: 30)
    c = package('ccc', downloads: 9)
    shared = @registry.maintainers.create!(uuid: 'shared', total_downloads: 81)
    shared.packages << [a, b, c]
    single = @registry.maintainers.create!(uuid: 'single', total_downloads: 42)
    single.packages << a
    hidden = @registry.maintainers.create!(uuid: 'hidden', total_downloads: 0, packages_count: -1)
    hidden.packages << b
    stub_request(:get, "#{@base}/aaa,bbb").to_return(body: '{"aaa":{"downloads":0},"bbb":{"downloads":100}}')
    UpdateDownloadCountsWorker.new.perform(@registry.id, %w[aaa bbb])
    assert_equal 109, shared.reload.total_downloads
    assert_equal 0, single.reload.total_downloads
    assert_equal 0, hidden.reload.total_downloads
  end
end
