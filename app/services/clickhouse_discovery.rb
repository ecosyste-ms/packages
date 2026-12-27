class ClickhouseDiscovery < ClickhouseReader
  STARS = "dictGetOrNull('repository_stats', 'stargazers_count', toUInt64(id))".freeze
  FIELDS = {
    "dependent_repos_count" => "dependent_repos_count",
    "stargazers_count" => STARS,
    "forks_count" => "dictGetOrNull('repository_stats', 'forks_count', toUInt64(id))",
    "dependent_packages_count" => "dependent_packages_count",
    "docker_downloads_count" => "docker_downloads_count",
    "docker_dependents_count" => "docker_dependents_count"
  }.freeze
  HIGH_DOWNLOADS = "PREWHERE downloads > 100000".freeze
  UNSEEN = "#{HIGH_DOWNLOADS} WHERE #{STARS} BETWEEN 1 AND 99".freeze
  FRESH = <<~SQL.squish.freeze
    throwIf(ifNull((SELECT refreshed_at FROM registry_packages LIMIT 1), toDateTime(0))
            < now() - INTERVAL 5 MINUTE, 'Registry catalog is stale') = 0
  SQL

  def self.counts(filter, bindings = {})
    rows = query(<<~SQL, bindings)
      SELECT registry_id, count() AS total FROM registry_packages
      #{filter} AND #{FRESH} GROUP BY registry_id
    SQL
    rows.to_h { |row| [Integer(row.fetch("registry_id")), Integer(row.fetch("total"))] }
  end

  def self.unseen(registry, scope, pagy)
    ClickhousePackageFeed.check!(coverage: HIGH_DOWNLOADS)
    bindings = {limit: pagy.limit + 1, offset: pagy.offset}
    bindings[:registry] = registry.id if registry
    rows = query(<<~SQL, bindings)
      SELECT id FROM registry_packages #{UNSEEN} AND #{FRESH}
      #{"AND registry_id = {registry:Int32}" if registry}
      ORDER BY #{STARS}, id LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL
    ids = rows.map { |row| Integer(row.fetch("id")) }
    packages = scope.where(id: ids).index_by(&:id)
    return unless packages.size == ids.size

    [pagy.finalize(ids.size), packages.values_at(*ids.first(pagy.limit)), counts(UNSEEN)]
  end

  def self.scatter(registry, excluded, field)
    filter = "WHERE critical AND downloads > 0 AND registry_id NOT IN {excluded:Array(Int32)}"
    bindings = {excluded: excluded.to_json}
    page = bindings.dup
    page[:registry] = registry.id if registry
    selection = registry ? "#{filter} AND registry_id = {registry:Int32}" : filter
    if %w[stargazers_count forks_count].include?(field)
      ClickhousePackageFeed.check!(coverage: selection, bindings: page)
    else
      ClickhousePackageFeed.check!
    end
    rows = query(<<~SQL, page)
      SELECT downloads, #{FIELDS.fetch(field)} AS comparison FROM registry_packages #{selection} AND #{FRESH}
      ORDER BY downloads DESC, id LIMIT 9000
    SQL
    points = rows.filter_map do |row|
      [Integer(row.fetch("downloads")), Integer(row["comparison"])] if row["comparison"]
    end
    [points, counts(filter, bindings)]
  end
end
