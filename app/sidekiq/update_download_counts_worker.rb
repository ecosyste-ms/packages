class UpdateDownloadCountsWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  include NpmRateLimitRetry

  REQUESTS_PER_SECOND = 3
  # Reserve 300 requests per ten minutes for new packages, top refreshes and retries.
  CURSOR_REQUESTS = REQUESTS_PER_SECOND * 600 - 300

  sidekiq_options queue: :low, retry: 3, lock: :until_executed, lock_ttl: 1.day.to_i
  sidekiq_throttle threshold: { limit: REQUESTS_PER_SECOND, period: 1.second }

  def self.enqueue_batches(registry_id, names)
    scoped, unscoped = names.partition { |name| name.start_with?('@') }
    batches = unscoped.each_slice(Ecosystem::Npm::BULK_DOWNLOADS_LIMIT).to_a
    batches.concat(scoped.map { |name| [name] })
    return if batches.empty?

    start = Time.now.to_f
    times = batches.each_index.map { |i| start + i.fdiv(REQUESTS_PER_SECOND) }
    perform_bulk(batches.map { |batch| [registry_id, batch] }, at: times)
  end

  def perform(registry_id, names)
    Registry.find_by(id: registry_id, ecosystem: 'npm')&.update_download_counts(names)
  rescue Ecosystem::Npm::InvalidBatch
    names.each_slice((names.size + 1) / 2) { |half| self.class.perform_async(registry_id, half) }
  end
end
