module RegistryMetrics
  COOLDOWN_HOSTS = %w[registry.npmjs.org api.npmjs.org crates.io pkg.go.dev artifacthub.io salsa.debian.org quay.io].freeze

  def self.record
    yield
  rescue StandardError => error
    Rails.logger.warn("Registry metrics unavailable: #{error.class}")
  end

  def self.quota(host, headers)
    return unless headers

    remaining = case host
                when 'api.github.com', 'hex.pm' then headers['x-ratelimit-remaining']
                when 'salsa.debian.org' then headers['ratelimit-remaining']
                when 'huggingface.co' then headers['ratelimit'].to_s[/\A"api";r=(\d+)(?:;|\z)/, 1]
                end
    return unless remaining.to_s.match?(/\A\d{1,12}\z/)

    Appsignal.add_distribution_value('registry_rate_limit_remaining', remaining.to_i, host: host)
  end

  def self.cooldown_host(key)
    host = key.split(':')[-2]
    COOLDOWN_HOSTS.include?(host) ? host : 'other'
  end

  def self.wait(host)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
  ensure
    record do
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      Appsignal.add_distribution_value('registry_wait_ms', elapsed * 1000, host: host)
    end
  end

  def self.sync(ecosystem, source, package = nil)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    context = { previous: package&.read_attribute(:last_synced_at) }
    result = yield ->(**attributes) { context.merge!(attributes) }
    outcome = if context[:missing]
                'missing_metadata'
              elsif result.is_a?(Package)
                'success'
              elsif result.nil?
                'skipped'
              else
                'failed'
              end
    result
  rescue Ecosystem::Npm::Deferred
    outcome = 'deferred'
    raise
  rescue Ecosystem::Base::RateLimited, Ecosystem::Cargo::RateLimited => error
    outcome = error.cooldown ? 'deferred' : 'rate_limited'
    raise
  rescue Ecosystem::Npm::RateLimited, Ecosystem::Snap::RateLimited
    outcome = 'rate_limited'
    raise
  ensure
    record do
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      tags = { ecosystem: ecosystem.to_s.downcase, source: source, outcome: outcome || 'error' }
      Appsignal.add_distribution_value('registry_sync_duration_ms', elapsed * 1000, tags)
      if outcome == 'success' && context[:previous]
        Appsignal.add_distribution_value('registry_sync_interval_seconds', Time.current - context[:previous],
                                         ecosystem: tags[:ecosystem], source: source, tier: tier(result))
      end
    end
  end

  def self.tier(package)
    return 'critical' if package.critical

    package.sync_cooldown == Package::POPULAR_SYNC_COOLDOWN ? 'popular' : 'regular'
  end
end
