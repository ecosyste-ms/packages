class ClickhousePackageFeed < ClickhouseReader
  # View refreshes continue during a PeerDB outage. Quiet feeds also fall back.
  def self.check!(coverage: nil, bindings: {}, repository_stats: false)
    checks = [<<~SQL.squish]
      (SELECT maxIf(updated_at, updated_at <= now64(6)) FROM registry_packages)
        >= now() - INTERVAL 5 MINUTE AS packages
    SQL
    if repository_stats || coverage
      checks << <<~SQL.squish
        (SELECT fromUnixTimestamp64Nano(max(version)) FROM repository_counts)
          >= now() - INTERVAL 15 MINUTE AS replay
      SQL
      checks << "(SELECT loaded_at FROM repository_stats_health) >= now() - INTERVAL 15 MINUTE AS dictionary"
    end
    if coverage
      checks << <<~SQL.squish
        (SELECT countIf(NOT dictHas('repository_stats', toUInt64(id)))
         FROM registry_packages #{coverage}) = 0 AS coverage
      SQL
    end

    row = query("SELECT #{checks.join(', ')}", bindings).first
    raise Unavailable, "missing feed status" unless row && row.size == checks.size

    failed = row.reject { |_, value| value == 1 || value == true }
    raise Unavailable, "stale or incomplete #{failed.keys.join(', ')}" if failed.any?
  end
end
