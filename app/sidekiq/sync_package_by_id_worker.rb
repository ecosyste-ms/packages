class SyncPackageByIdWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include RegistryRateLimitRetry
  sidekiq_options queue: :critical, lock: :until_executed, lock_ttl: 1.day.to_i, unique_across_queues: true
  sidekiq_throttle_as :registry_host

  def perform(registry_id, package_id)
    Package.find_by_id(package_id).try(:sync)
  end
end
