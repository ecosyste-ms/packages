require 'sidekiq/api'

class UpdateDownloadCountsWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include RegistryRateLimitRetry

  QUEUE = 'npm_downloads'

  sidekiq_options queue: QUEUE, retry: 3, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle threshold: {
    limit: ->(registry_id, *) { request_limit(registry_id) },
    period: ->(registry_id, *) { request_period(registry_id) }
  }, requeue: { to: QUEUE }

  def self.request_limit(registry_id)
    [Registry.downloads_rate_limit_for(registry_id).floor, 1].max
  end

  def self.request_period(registry_id)
    (1.0 / Registry.downloads_rate_limit_for(registry_id)).ceil
  end

  def self.request_interval(registry_id)
    request_period(registry_id).fdiv(request_limit(registry_id))
  end

  def self.cursor_budget(registry_id)
    # Reserve one third of each ten-minute window for new packages, top refreshes and retries.
    [400 * request_limit(registry_id) / request_period(registry_id), 1].max
  end

  def self.backlogged?(registry_id)
    Sidekiq::Queue.new(QUEUE).size >= cursor_budget(registry_id)
  end

  def self.enqueue_batches(registry_id, names)
    scoped, unscoped = names.partition { |name| name.start_with?('@') }
    batches = unscoped.each_slice(Ecosystem::Npm::BULK_DOWNLOADS_LIMIT).to_a
    batches.concat(scoped.map { |name| [name] })
    return if batches.empty?

    start = Time.now.to_f
    interval = request_interval(registry_id)
    times = batches.each_index.map { |i| start + i * interval }
    perform_bulk(batches.map { |batch| [registry_id, batch] }, at: times)
  end

  def perform(registry_id, names)
    Registry.find_by(id: registry_id, ecosystem: 'npm')&.update_download_counts(names)
  rescue Ecosystem::Npm::InvalidBatch
    names.each_slice((names.size + 1) / 2) { |half| self.class.perform_async(registry_id, half) }
  end
end
