module RegistryRateLimitRetry
  extend ActiveSupport::Concern

  included do
    sidekiq_retry_in do |count, error|
      case error
      when Ecosystem::Npm::RateLimited
        error.delay + rand(60)
      when Ecosystem::Cargo::RateLimited, Ecosystem::Base::RateLimited
        # Keep Sidekiq's longer backoff during sustained throttling.
        [count**4 + 15, error.delay].max + rand(60)
      end
    end
  end
end
