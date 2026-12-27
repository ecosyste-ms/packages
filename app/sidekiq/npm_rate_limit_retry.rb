module NpmRateLimitRetry
  extend ActiveSupport::Concern

  included do
    sidekiq_retry_in do |_count, error|
      error.delay + rand(60) if error.is_a?(Ecosystem::Npm::RateLimited)
    end
  end
end
