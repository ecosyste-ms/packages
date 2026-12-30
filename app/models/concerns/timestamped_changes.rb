# frozen_string_literal: true

module TimestampedChanges
  def sync_recent_packages_incrementally?
    true
  end

  def sync_recently_updated_packages_async(period: 15.minutes)
    key = "#{@registry.ecosystem}_changes_cursor"
    cursor = @registry.with_lock do
      @registry.metadata.to_h[key] || [period.ago.utc.iso8601(9), ''].tap do |start|
        @registry.merge_metadata_key(key, start)
      end
    end

    # A single catalog commit can span more than one sync budget.
    grouped = recent_changes_since(Time.iso8601(cursor.first)).group_by { |_, name| name }
    changes = grouped.filter_map do |name, events|
      raise 'Invalid package name' unless name.is_a?(String) && name.present?
      time = events.map(&:first).max
      entry = [time.utc.iso8601(9), name]
      entry if (entry <=> cursor).positive?
    end.sort
    return if changes.empty?

    @registry.with_lock do
      next unless @registry.metadata.to_h[key] == cursor
      budget = @registry.sync_budget(period)
      changes = changes.first(budget) if budget
      next if changes.empty?
      enqueue_changes(changes, grouped)
      @registry.merge_metadata_key(key, changes.last)
    end
  end

  def change_arguments(_events)
    []
  end

  def enqueue_changes(changes, grouped)
    recent = @registry.packages.where(name: changes.map(&:last))
      .where('last_synced_at > ?', 10.minutes.ago).pluck(:name, :last_synced_at).to_h
    changes.each_slice(1_000) do |batch|
      jobs = batch.map do |timestamp, name|
        [@registry.id, name, true, timestamp, *change_arguments(grouped.fetch(name))]
      end
      times = batch.map do |_, name|
        recent[name] ? (recent[name] + 10.minutes).to_f : Time.current.to_f
      end
      SyncPackageWorker.perform_bulk(jobs, at: times)
    end
  end
end
