require "test_helper"

class CheckPackageStatusWorkerTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @package = @registry.packages.create!(name: 'foo', ecosystem: 'rubygems')
  end

  test "an unavailable distribution index preserves the package and its versions" do
    %w[adelie alpine postmarketos ips openbsd].each do |eco|
      registry = Registry.create!(name: eco, url: "https://#{eco}.example", ecosystem: eco,
                                  metadata: { 'sqlports_tgz' => 'sqlports-1.tgz' })
      package = registry.packages.create!(name: 'example', ecosystem: eco, status: 'active')
      version = package.versions.create!(registry: registry, number: '1.0')
      registry.ecosystem_class.any_instance.stubs(:download_and_cache).returns(nil)

      CheckPackageStatusWorker.new.perform(registry.id, package.id)

      assert_equal 'active', package.reload[:status], eco
      assert_not_equal 'removed', version.reload.status, eco
      assert package.last_status_checked_at, eco
    end
  end

  test "a missing Alpine component prevents removal until the full index is available" do
    registry = Registry.create!(name: 'alpine', url: 'https://alpine.example', ecosystem: 'alpine', version: 'v3.20')
    package = registry.packages.create!(name: 'example', ecosystem: 'alpine', status: 'active')
    Tempfile.create('APKINDEX') do |file|
      file.write("P:another\nV:1.0\n")
      file.flush
      Ecosystem::Alpine.any_instance.stubs(:download_and_cache).returns(file.path, nil, file.path, file.path)
      worker = CheckPackageStatusWorker.new
      worker.perform(registry.id, package.id)
      assert_equal 'active', package.reload[:status]
      worker.perform(registry.id, package.id)
      assert_equal 'removed', package.reload[:status]
    end
  end

  test "perform calls Package#check_status" do
    Package.any_instance.expects(:check_status)
    CheckPackageStatusWorker.new.perform(@registry.id, @package.id)
  end

  test "perform is a no-op for missing package" do
    assert_nothing_raised do
      CheckPackageStatusWorker.new.perform(@registry.id, 0)
    end
  end

  test "check_status_async enqueues CheckPackageStatusWorker with registry_id and package_id" do
    CheckPackageStatusWorker.expects(:perform_async).with(@registry.id, @package.id)
    @package.check_status_async
  end

  test "shares the registry_host throttle strategy" do
    assert_same Sidekiq::Throttled::Registry.get(:registry_host),
                Sidekiq::Throttled::Registry.get('CheckPackageStatusWorker')
  end
end
