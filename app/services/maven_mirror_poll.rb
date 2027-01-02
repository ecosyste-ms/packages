require 'sidekiq/api'

class MavenMirrorPoll
  CURSOR_KEY = 'maven_mirror_poll'

  def initialize(registry)
    @registry = registry
  end

  def enqueue(period)
    versions = Sidekiq::Queue.new('versions')
    return 0 if versions.latency >= period.to_f || Sidekiq::Queue.new('critical').latency >= period.to_f
    return 0 if versions.size > 10_000

    # Leave capacity for imports and other work on the same host.
    budget = @registry.sync_budget(period) || period.to_i
    return if budget.zero?
    limit = [budget * 3 / 4, 1].max - pending_checks(versions, Time.current + period)
    return 0 unless limit.positive?

    cursor = @registry.metadata.to_h.fetch(CURSOR_KEY, {})
    scope = @registry.packages.where("status IS DISTINCT FROM 'removed'")
    priority = page(scope.where(critical: true), cursor['critical'], limit / 10)
    regular = page(scope, cursor['all'], limit - priority.size)
    ids = (priority + regular).map(&:last).uniq
    return 0 if ids.empty?

    start = Time.current.to_f
    times = ids.each_index.map { |i| start + i * period.to_f / ids.size }
    MavenMirrorWorker.perform_bulk(ids.map { |id| [@registry.id, id] }, at: times)
    @registry.merge_metadata_key(CURSOR_KEY, { 'all' => regular.last&.first, 'critical' => priority.last&.first || cursor['critical'] })
    ids.size
  end

  def pending_checks(versions, cutoff)
    pending = Set.new
    record = lambda do |job|
      pending << job.jid if job.klass == 'MavenMirrorWorker' && job.args.first == @registry.id
    end
    versions.each(&record)
    [Sidekiq::ScheduledSet.new, Sidekiq::RetrySet.new].each do |set|
      set.scan('MavenMirrorWorker').each { |job| record.call(job) if job.at <= cutoff }
    end
    pending.size
  end

  def page(scope, after, limit)
    return [] if limit.zero?
    scope = scope.order(:name).limit(limit)
    rows = after ? scope.where('name > ?', after).pluck(:name, :id) : []
    rows.empty? ? scope.pluck(:name, :id) : rows
  end
end
