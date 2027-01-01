require "test_helper"

class NpmRevalidationTest < ActiveSupport::TestCase
  test 'unchanged checks reuse one entry and require a full import after seven days' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'base62', ecosystem: 'npm', last_synced_at: 2.days.ago)
    url = 'https://registry.npmjs.org/base62'
    stub_request(:get, url).to_return(body: file_fixture('npm/base62'), headers: { 'ETag' => '"one"' })
    conditional = stub_request(:get, url).with(headers: { 'If-None-Match' => '"one"' }).to_return(status: 304)
    keys = []
    Appsignal.stubs(:increment_counter).with { |name, *| name != 'registry_http_cache_hits' }
    Appsignal.stubs(:add_distribution_value).with { |name, *| %w[registry_sync_duration_ms registry_sync_interval_seconds].exclude?(name) }
    Appsignal.expects(:increment_counter).with('registry_http_cache_hits', 1, ecosystem: 'npm').times(4)
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
                                                 { ecosystem: 'npm', source: 'by_id', outcome: 'success' }).times(6)
    Appsignal.expects(:add_distribution_value).with('registry_sync_interval_seconds', anything,
                                                 ecosystem: 'npm', source: 'by_id', tier: 'regular').times(6)
    capture = ->(event) { keys << event.payload[:key] if event.payload[:key].include?('registry-etag') }

    ActiveSupport::Notifications.subscribed(capture, 'cache_write.active_support') do
      [0, 2, 4, 6, 8, 10].each do |day|
        travel day.days do
          SyncPackageByIdWorker.new.perform(registry.id, package.id)
          assert_in_delta Time.current, package.reload.last_status_checked_at, 1
          assert_requested conditional, times: 3 if day == 8
        end
      end
    end

    assert_equal 1, keys.uniq.size
    assert_requested conditional, times: 4
  end

  test 'forced sync bypasses the validator and invalidates the previous import' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'base62', ecosystem: 'npm', last_synced_at: 2.days.ago)
    url = 'https://registry.npmjs.org/base62'
    stub_request(:get, url).to_return(body: file_fixture('npm/base62'), headers: { 'ETag' => '"one"' })
    SyncPackageByIdWorker.new.perform(registry.id, package.id)
    travel(1.hour) { SyncPackageWorker.new.perform(registry.id, package.name, true) }
    travel(2.days) { SyncPackageByIdWorker.new.perform(registry.id, package.id) }
    assert_not_requested :get, url, headers: { 'If-None-Match' => '"one"' }
    assert_in_delta 2.days.from_now, package.reload.last_synced_at, 2
  end

  test 'scheduled npm sync revalidates a completed import and still imports changed releases' do
    UpdateDependentReposCountWorker.expects(:perform_async).never
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    package = registry.packages.create!(name: 'base62', ecosystem: 'npm', last_synced_at: 2.days.ago)
    url = 'https://registry.npmjs.org/base62'
    body = JSON.parse(file_fixture('npm/base62').read)
    latest = body['versions'].keys.last
    initial = body.deep_dup
    initial['versions'].delete(latest)
    stub_request(:get, url).to_return(body: initial.to_json, headers: { 'ETag' => 'W/"one"' })
    sync = -> { SyncPackageByIdWorker.new.perform(registry.id, package.id) }
    sync.call
    original = package.reload.versions.pluck(:id)
    assert original.any?
    refute package.versions.exists?(number: latest)

    conditional = stub_request(:get, url).with(headers: { 'If-None-Match' => 'W/"one"' })
      .to_return(status: 304).then.to_return(body: body.to_json, headers: { 'ETag' => '"two"' })
    travel 2.days do
      sync.call
      assert_in_delta Time.current, package.reload.last_synced_at, 1
      assert_equal original.sort, package.versions.pluck(:id).sort
      assert_requested conditional, times: 1
    end
    travel 4.days do
      sync.call
      assert package.versions.exists?(number: latest)
    end
  end
end
