class RetryCargoDependenciesWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job

  sidekiq_options queue: :versions, retry: 5, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host
  sidekiq_retry_in(&RetryVersionDependenciesWorker.sidekiq_retry_in_block)

  def perform(registry_id, package_id, unlisted = [])
    package = Package.find_by(id: package_id, registry_id: registry_id)
    return unless package && package.registry.ecosystem_instance.is_a?(Ecosystem::Cargo)

    package.registry.import_version_dependencies(package, package.name, package.versions, { cargo_unlisted: unlisted.to_set })
  end
end
