class SyncArchPackagesWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  sidekiq_options queue: :critical, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  def perform(registry_id, names)
    registry = Registry.find_by(id: registry_id, ecosystem: 'arch')
    return unless registry

    registry.ecosystem_instance.sync_recent_packages(names)
  end
end
