class ResolveUpstreamRepositoryWorker
  include Sidekiq::Worker
  sidekiq_options queue: :repo_metadata, lock: :until_executing, lock_ttl: 1.hour.to_i

  def perform(package_id)
    package = Package.find_by_id(package_id)
    return unless package&.registry&.ecosystem_instance.is_a?(Ecosystem::Deb)

    package.resolve_upstream_repository_id
  end
end
