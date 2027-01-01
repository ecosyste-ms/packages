class SyncPackageWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include RegistryRateLimitRetry
  sidekiq_options queue: :critical, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle_as :registry_host

  NUGET_RETRY_DELAYS = [2.minutes, 5.minutes, 15.minutes].freeze

  # Include the change timestamp in the job lock so a running sync cannot suppress a newer release.
  def perform(registry_id, name, force = false, changed_at = nil, expected_versions = nil, attempt = 0)
    registry = Registry.find_by_id(registry_id)
    return if registry.nil? || registry.deno_archive? || registry.sync_in_batches?

    if expected_versions.present? && registry.ecosystem_instance.is_a?(Ecosystem::Nuget)
      missing = registry.ecosystem_instance.missing_registration_versions(name, expected_versions)
      if missing.any?
        delay = NUGET_RETRY_DELAYS[attempt]
        if delay
          return self.class.perform_in(delay, registry_id, name, force, changed_at, expected_versions, attempt + 1)
        end
        logger.warn "NuGet registration still missing #{name} versions #{missing.join(', ')} after #{attempt} retries"
      end
    end

    RegistryMetrics.sync(registry.ecosystem, 'by_name') do |observe|
      registry.sync_package(name, force: force, &observe)
    end
  end
end
