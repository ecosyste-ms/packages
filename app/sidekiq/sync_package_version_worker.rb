class SyncPackageVersionWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include RegistryRateLimitRetry
  sidekiq_options queue: :versions,
                  lock: :until_executed,
                  lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  def perform(registry_id, name, version)
    registry = Registry.find_for_sync(registry_id)
    return unless registry

    package = registry.packages.find_by(name: name)
    return if package&.versions&.exists?(number: version)

    RegistryMetrics.sync(registry.ecosystem, 'version') do |observe|
      registry.sync_package(name, force: package.present?, version: version, &observe)
    end
  end
end
