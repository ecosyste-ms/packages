class ClickhouseDependents < ClickhouseReader
  STARS = "dictGetOrNull('repository_stats', 'stargazers_count', toUInt64(source))".freeze
  SORTS = {
    id: "source",
    stargazers_count: "#{STARS} DESC NULLS LAST, source",
    forks_count: "dictGetOrNull('repository_stats', 'forks_count', toUInt64(source)) DESC NULLS LAST, source",
    downloads: "downloads DESC NULLS LAST, source",
    dependent_packages_count: "by_count DESC NULLS LAST, source",
    latest_release_published_at: "released DESC NULLS FIRST, source",
    release_nulls_last: "released DESC NULLS LAST, source"
  }.freeze

  def initialize(package_id)
    @package_id = Integer(package_id)
    raise ArgumentError, "invalid package ID" unless @package_id.positive?
  end

  def counts
    row = query("SELECT historical, current_count FROM all_counts WHERE id = {target:UInt64}").first
    return unless row

    { historical: Integer(row.fetch("historical")), latest: Integer(row.fetch("current_count")) }
  end

  def kinds(latest: true, min_stars: nil)
    filter, params = filters(latest, min_stars)
    rows = query(<<~SQL, params)
      SELECT kind, count() AS total
      FROM edges WHERE #{filter}
      GROUP BY kind
    SQL
    rows.to_h { |row| [row.fetch("kind"), Integer(row.fetch("total"))] }
  end

  def filtered_count(latest:, min_stars:)
    filter, params = filters(latest, min_stars)
    Integer(query("SELECT count() AS total FROM ranked WHERE #{filter}", params).first.fetch("total"))
  end

  def filters(latest, min_stars)
    filter = conditions(latest)
    return [filter, {}] if min_stars.nil?

    ["#{filter} AND #{STARS} >= {min_stars:Int64}", { min_stars: min_stars }]
  end

  def ids(latest: true, kind: nil, sort: :id, page: 1, per_page: 100, min_stars: nil)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid per_page" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    filter, params = filters(latest, min_stars)
    params.merge!(limit: per_page, offset: (page - 1) * per_page)
    if kind.present?
      # ClickHouse parses backslash escapes in HTTP string parameters.
      params[:kind_hex] = kind.unpack1("H*")
      filter += " AND source IN (SELECT source FROM edges WHERE #{conditions(latest)} AND kind = unhex({kind_hex:String}))"
    end

    rows = query(<<~SQL, params)
      SELECT source FROM ranked WHERE #{filter}
      ORDER BY #{SORTS.fetch(sort)}
      LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL
    rows.map { |row| Integer(row.fetch("source")) }
  end

  def conditions(latest)
    raise ArgumentError, "latest must be a boolean" unless [true, false].include?(latest)

    latest ? "target = {target:UInt64} AND current_edge = 1" : "target = {target:UInt64}"
  end

  def query(sql, params = {})
    self.class.query(sql, params.merge(target: @package_id))
  end
end
