class RepositoryPingWorker
  include Sidekiq::Worker
  sidekiq_options queue: :repo_metadata

  def perform(url, ids)
    RepositoryRefresh.process_ping(url, ids)
  end
end
