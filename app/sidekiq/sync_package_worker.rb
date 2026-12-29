class SyncPackageWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include NpmRateLimitRetry
  sidekiq_options queue: :critical, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  # Include the change timestamp in the job lock so a running sync cannot suppress a newer release.
  def perform(registry_id, name, force = false, _changed_at = nil)
    registry = Registry.find_by_id(registry_id)
    return if registry.nil? || registry.deno_archive? || registry.sync_in_batches?

    registry.sync_package(name, force: force)
  end
end
