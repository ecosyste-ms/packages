require "test_helper"

class SyncPackageByIdWorkerTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @package = @registry.packages.create!(name: 'foo', ecosystem: 'rubygems')
  end

  test "queued Deno jobs finish without contacting the registry or changing status" do
    registry = Registry.create!(name: "deno.land", url: "https://deno.land", ecosystem: "deno")
    package = registry.packages.create!(name: "oak", ecosystem: "deno", status: "removed")
    Registry.any_instance.expects(:sync_package).never
    SyncPackageByIdWorker.new.perform(registry.id, package.id)
    SyncPackageWorker.new.perform(registry.id, package.name)
    assert_equal "removed", package.reload.status
    assert_nil package.last_synced_at
  end

  test "a critical refresh makes a scheduled historical fetch unnecessary" do
    @package.update!(status: "active", last_synced_at: 2.months.ago)
    @registry.stubs(:pending_package_syncs).returns(0)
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
