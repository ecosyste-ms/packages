require "test_helper"

class SyncPackageByIdWorkerTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @package = @registry.packages.create!(name: 'foo', ecosystem: 'rubygems')
  end

  test "read-only registries skip pings and previously queued jobs" do
    SyncPackageByIdWorker.expects(:perform_async).never
    SyncPackageWorker.expects(:perform_async).never
    Registry.any_instance.expects(:sync_package).never
    Package.any_instance.expects(:check_status).never
    { 'deno.land' => 'deno', 'Bower.io' => 'bower', 'cocoapods.org' => 'cocoapods' }.each do |host, ecosystem|
      registry = Registry.create!(name: host, url: "https://#{host}", ecosystem: ecosystem)
      package = registry.packages.create!(name: "example", ecosystem: ecosystem, status: "removed")
      registry.sync_package_async("missing")
      package.sync_async
      SyncPackageByIdWorker.new.perform(registry.id, package.id)
      SyncPackageWorker.new.perform(registry.id, package.name)
      SyncPackageVersionWorker.new.perform(registry.id, package.name, '1.0')
      CheckPackageStatusWorker.new.perform(registry.id, package.id)
      assert_equal "removed", package.reload.status
      assert_nil package.last_synced_at
      assert_not_includes Registry.frequently_synced, registry
    end
  end

  test "retiring a registry stops version and maintainer jobs queued before retirement" do
    @registry.update!(metadata: { lifecycle: { status: 'read_only' } })
    @package.reload
    UpdateVersionsWorker.expects(:perform_async).never
    SyncMaintainersWorker.expects(:perform_async).never
    Package.any_instance.expects(:update_versions).never
    Package.any_instance.expects(:sync_maintainers).never

    @package.update_versions_async
    @package.sync_maintainers_async
    UpdateVersionsWorker.new.perform(@package.id)
    SyncMaintainersWorker.new.perform(@package.id)
  end

  test "a critical refresh makes a scheduled historical fetch unnecessary" do
    @package.update!(status: "active", last_synced_at: 2.months.ago)
    @registry.stubs(:pending_package_syncs).returns([0, 0])
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages
    @package.sync_async
    historical, ping = SyncPackageByIdWorker.jobs
    assert_equal "low", historical["queue"]
    assert_equal "critical", ping["queue"]
    Package.any_instance.expects(:sync).once
    worker = SyncPackageByIdWorker.new
    worker.perform(*ping["args"])
    @package.update!(last_synced_at: Time.current)
    worker.perform(*historical["args"])
  ensure
    SyncPackageByIdWorker.clear
  end

  test "perform calls Package#sync" do
    Package.any_instance.expects(:sync)
    SyncPackageByIdWorker.new.perform(@registry.id, @package.id)
  end

  test "perform is a no-op for missing package" do
    assert_nothing_raised { SyncPackageByIdWorker.new.perform(@registry.id, 0) }
  end

  test "sync_async enqueues SyncPackageByIdWorker with registry_id and package_id" do
    Registry.any_instance.stubs(:sync_in_batches?).returns(false)
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, @package.id)
    @package.sync_async
  end

  test "shares the registry_host throttle strategy" do
    assert_same Sidekiq::Throttled::Registry.get(:registry_host),
                Sidekiq::Throttled::Registry.get('SyncPackageByIdWorker')
  end
end
