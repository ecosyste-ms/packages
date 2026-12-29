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
    latest = {}
    recent_changes_since(Time.iso8601(cursor.first)).each do |time, name|
      raise 'Invalid package name' unless name.is_a?(String) && name.present?
      latest[name] = time if !latest.key?(name) || time > latest[name]
    end
    changes = latest.filter_map do |name, time|
      entry = [time.utc.iso8601(9), name]
      entry if (entry <=> cursor).positive?
    end.sort
    budget = @registry.sync_budget(period)
    changes = changes.first(budget) if budget
    return if changes.empty?

    @registry.with_lock do
      next unless @registry.metadata.to_h[key] == cursor
      @registry.enqueue_recent_packages(changes.map(&:last), period: period)
      @registry.merge_metadata_key(key, changes.last)
    end
  end
end
