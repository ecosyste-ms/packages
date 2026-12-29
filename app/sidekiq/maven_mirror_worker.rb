class MavenMirrorWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  sidekiq_options queue: :versions, retry: 5, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  def perform(registry_id, package_id)
    registry = Registry.find_by_id(registry_id)
    return unless registry&.ecosystem_instance.is_a?(Ecosystem::Maven) && registry.ecosystem_instance.sync_recent_packages_incrementally?

    package = registry.packages.find_by(id: package_id)
    registry.ecosystem_instance.check_mirror_versions(package) if package && package.status != 'removed'
  end
end
