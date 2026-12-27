require "test_helper"
require 'rake'

class UpdateDownloadCountsWorkerTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('packages:update_download_counts')
    @registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    @base = 'https://api.npmjs.org/downloads/point/last-month'
    @keys = %w[api.npmjs.org registry.npmjs.org].map { |host| "packages:test:npm:#{host}:cooldown" }
    REDIS.del(*@keys)
    UpdateDownloadCountsWorker.clear
  end

  teardown do
    REDIS.del(*@keys)
    UpdateDownloadCountsWorker.clear
  end

  def package(name, **attrs)
    @registry.packages.create!(name: name, ecosystem: 'npm', **attrs)
  end

  test 'cursor refresh separates scoped packages, skips fresh and removed names and wraps' do
    a = package('aaa', downloads: 42)
    b = package('bbb', downloads: 50)
    scoped = package('@scope/pkg')
    package('fresh', downloads_updated_at: Time.current)
    package('gone', status: 'removed')
    stub_request(:get, "#{@base}/aaa,bbb").to_return(body: '{"aaa":{"downloads":0},"bbb":null}')
    stub_request(:get, "#{@base}/%40scope/pkg").to_return(body: '{"downloads":7}')
    task = Rake::Task['packages:update_download_counts']
    task.execute
    assert_equal 2, UpdateDownloadCountsWorker.jobs.size
    UpdateDownloadCountsWorker.drain
    assert_equal 0, a.reload.downloads
    assert_not_nil a.downloads_updated_at
    assert_equal 50, b.reload.downloads
    assert_nil b.downloads_updated_at
    assert_equal 7, scoped.reload.downloads
    assert_equal 'fresh', @registry.reload.metadata['download_counts_cursor']
    task.execute
    assert_equal '', @registry.reload.metadata['download_counts_cursor']
  end

  test 'top refresh rechecks freshness at execution and leaves the cursor alone' do
    a = package('aaa', downloads: 50)
    b = package('bbb', downloads: 30)
    Rake::Task['packages:update_top_download_counts'].execute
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
    assert_in_delta 1.0 / 3, jobs.last.fetch('at') - jobs.first.fetch('at'), 0.01
    refute_same Sidekiq::Throttled::Registry.get(:registry_host),
                Sidekiq::Throttled::Registry.get('UpdateDownloadCountsWorker')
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
    2.times do
      error = assert_raises(Ecosystem::Npm::RateLimited) { UpdateDownloadCountsWorker.new.perform(@registry.id, ['aaa']) }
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
end
