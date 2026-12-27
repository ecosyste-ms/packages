class RefreshRepositoryWorker
  include Sidekiq::Worker
  include Sidekiq::Throttled::Job
  sidekiq_options queue: :repo_metadata, lock: :until_executed, lock_ttl: 1.day.to_i,
                  lock_args_method: :lock_args
  sidekiq_throttle_as UpdateRepoMetadataWorker

  def self.lock_args(args)
    [args.first]
  end

  def perform(repository_id, url)
    RepositoryRefresh.new(repository_id, url).perform
  end
end
