require 'test_helper'

class IncrementalSyncLifecycleTest < ActiveSupport::TestCase
  test 'queued incremental jobs skip registries retired after discovery' do
    jobs = [
      ['clojars', SyncClojarsReleaseWorker, 'missionary'],
      ['arch', SyncArchPackagesWorker, ['curl']],
      ['conda', SyncCondaPackagesWorker, ['numpy'], 'checkpoint'],
      ['packagist', SyncPackagistChangeWorker, { 'type' => 'delete', 'package' => 'psr/log', 'time' => Time.current.to_i }]
    ]

    Registry.any_instance.expects(:sync_package).never
    Registry.any_instance.expects(:ecosystem_instance).never
    jobs.each do |ecosystem, worker, *args|
      registry = Registry.create!(name: ecosystem, url: "https://#{ecosystem}.example", ecosystem: ecosystem)
      registry.update!(metadata: { lifecycle: { status: 'read_only' } })
      worker.new.perform(registry.id, *args)
    end
  end
end
