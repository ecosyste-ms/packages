class UpdateVersionsWorker
  include Sidekiq::Worker
  include RegistryRateLimitRetry
  sidekiq_options lock: :until_executed, lock_ttl: 1.hour.to_i

  def perform(package_id)
    Package.find_by_id(package_id).try(:update_versions)
  end
end
