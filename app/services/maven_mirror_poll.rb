require 'sidekiq/api'

class MavenMirrorPoll
  CURSOR_KEY = 'maven_mirror_poll'

  def initialize(registry)
    @registry = registry
  end

  def enqueue(period)
    return 0 if %w[versions critical].any? { |queue| Sidekiq::Queue.new(queue).latency >= period.to_f }

    # Leave capacity for imports and other work on the same host.
    budget = @registry.sync_budget(period) || period.to_i
    return if budget.zero?
    limit = [budget * 3 / 4, 1].max
    cursor = @registry.metadata.to_h.fetch(CURSOR_KEY, {})
    scope = @registry.packages.where("status IS DISTINCT FROM 'removed'")
    priority = page(scope.where(critical: true), cursor['critical'], limit / 10)
    regular = page(scope, cursor['all'], limit - priority.size)
    ids = (priority + regular).map(&:last).uniq
    return 0 if ids.empty?

    start = Time.current.to_f
    times = ids.each_index.map { |i| start + i * period.to_f / ids.size }
    MavenMirrorWorker.perform_bulk(ids.map { |id| [@registry.id, id] }, at: times)
    @registry.merge_metadata_key(CURSOR_KEY, { 'all' => regular.last&.first, 'critical' => priority.last&.first })
    ids.size
  end

  def page(scope, after, limit)
    return [] if limit.zero?
    scope = scope.order(:name).limit(limit)
    rows = after ? scope.where('name > ?', after).pluck(:name, :id) : []
    rows.empty? ? scope.pluck(:name, :id) : rows
  end
end
