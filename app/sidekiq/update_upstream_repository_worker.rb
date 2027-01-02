class UpdateUpstreamRepositoryWorker
  include Sidekiq::Worker
  sidekiq_options queue: :low, lock: :until_executed, lock_ttl: 1.hour.to_i

  sidekiq_retry_in do |count, error|
    if error.is_a?(Ecosystem::Deb::PackagingFileForbidden)
      [1.hour.to_i, count**4 + 15].max + rand(0..600)
    elsif error.is_a?(Ecosystem::Deb::SalsaRateLimited)
      [REDIS.ttl(Ecosystem::Deb::SALSA_COOLDOWN), count**4 + 15].max + rand(0..600)
    end
  end

  def perform(package_id)
    package = Package.includes(:registry).find_by_id(package_id)
    return if package.nil?

    ecosystem = package.registry.ecosystem_instance
    ecosystem.update_upstream_repository(package) if ecosystem.respond_to?(:update_upstream_repository)
  end
end
