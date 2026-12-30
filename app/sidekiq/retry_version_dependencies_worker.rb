class RetryVersionDependenciesWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  sidekiq_options queue: :versions, retry: 5, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  sidekiq_retry_in do |count, error|
    minimum = error.is_a?(Ecosystem::Base::DependenciesUnavailable) ? error.retry_after : 0
    [120 * (3**count), minimum].max
  end

  def perform(registry_id, version_id)
    version = Version.find_by(id: version_id)
    package = version&.package
    return unless package && package.registry_id == registry_id
    return if version.dependencies.exists?

    registry = package.registry
    deps = registry.ecosystem_instance.dependencies_metadata(package.name, version.number, nil)
    registry.insert_missing_dependencies(package, deps.map { |dep| dep.merge(version_id: version.id) })
  end
end
