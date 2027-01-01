class RegistryDeferral
  include Sidekiq::ServerMiddleware

  def call(_worker, job, _queue)
    yield
  rescue Ecosystem::Npm::Deferred, Ecosystem::Helm::DependenciesDeferred => error
    # The original JID owns the until_executed lock.
    at = Time.now.to_f + error.delay + rand(60)
    raise unless Sidekiq::Client.push(job.merge("at" => at))
  end
end
