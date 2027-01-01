class UpdateVersionsWorker
  include Sidekiq::Worker
  include RegistryRateLimitRetry
  sidekiq_options lock: :until_executed, lock_ttl: 1.hour.to_i

  def perform(package_id)
    package = Package.find_by_id(package_id)
    return if package.nil? || package.registry.read_only?

    package.update_versions
  end
end
