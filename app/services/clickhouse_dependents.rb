class ClickhouseDependents < ClickhouseReader
  STARS = "dictGetOrNull('repository_stats', 'stargazers_count', toUInt64(source))".freeze
  SORTS = {
    stargazers_count: STARS,
    forks_count: "dictGetOrNull('repository_stats', 'forks_count', toUInt64(source))",
    downloads: "downloads",
    dependent_packages_count: "by_count",
    latest_release_published_at: "released",
    created_at: "created_at",
    updated_at: "updated_at",
    dependent_repos_count: "dependent_repos_count",
    versions_count: "versions_count",
    maintainers_count: "maintainers_count",
    docker_downloads_count: "docker_downloads_count",
    docker_dependents_count: "docker_dependents_count"
  }.freeze

  def self.page_options(params, html:)
    sort = params[:sort].presence
    if sort
      return unless sort.is_a?(String) && SORTS.key?(sort.to_sym)
      sort = sort.to_sym
    elsif params[:order].present?
      sort = :updated_at
    else
      sort = html ? :default_release : :id
    end

    filters = {}
    %i[min_downloads min_stars].each do |key|
      next if params[key].blank?
      return unless params[key].is_a?(String)

      filters[key] = params[key].to_i
    end
    unless html
      %i[created_after updated_after].each do |key|
        next if params[key].blank?
        filters[key] = timestamp(params[key])
        return unless filters[key]
      end
    end
    { sort: sort, ascending: params[:order] == "asc", filters: filters }
  end

  def initialize(package_id)
    @package_id = Integer(package_id)
    raise ArgumentError, "invalid package ID" unless @package_id.positive?
  end

  def counts
    cached_total(:counts) do
      row = query("SELECT historical, current_count FROM all_counts WHERE id = {target:UInt64}").first
      next unless row

      { historical: Integer(row.fetch("historical")), latest: Integer(row.fetch("current_count")) }
    end
  end

  def kinds(latest: true, **filters)
    where = conditions(latest)
    if filters.any?
      where += " AND source IN (SELECT source FROM serving WHERE #{ranked_conditions(latest, filters)})"
    end
    cached_total(:kinds, latest, filters) do
      rows = query(<<~SQL, filters)
        SELECT kind, count() AS total
        FROM edges WHERE #{where}
        GROUP BY kind
      SQL
      rows.to_h { |row| [row.fetch("kind"), Integer(row.fetch("total"))] }
    end
  end

  def filtered_count(latest:, **filters)
    where = ranked_conditions(latest, filters)
    cached_total(:filtered, latest, filters) do
      row = query("SELECT count() AS total FROM serving WHERE #{where}", filters).first
      Integer(row.fetch("total"))
    end
  end

  def cached_total(metric, latest = nil, filters = {}, &block)
    # Star counts come from a separately refreshed dictionary.
    return yield if filters[:min_stars]

    key = ["dependent-packages", ENV["CLICKHOUSE_DATABASE"], @package_id, metric, latest, filters]
    Rails.cache.fetch(key, expires_in: 24.hours, skip_nil: true, &block)
  end

  def ranked_conditions(latest, filters)
    clauses = ["section = 'ranked'", conditions(latest)]
    clauses << "#{STARS} >= {min_stars:Int64}" if filters[:min_stars]
    clauses << "downloads >= {min_downloads:Int64}" if filters[:min_downloads]
    clauses << "created_at > {created_after:DateTime64(6, 'UTC')}" if filters[:created_after]
    clauses << "updated_at > {updated_after:DateTime64(6, 'UTC')}" if filters[:updated_after]
    clauses.join(" AND ")
  end

  def ordering(sort, ascending)
    return "source" if sort == :id
    return "released DESC NULLS FIRST, source" if sort == :default_release

    "#{SORTS.fetch(sort)} #{ascending ? 'ASC' : 'DESC'} NULLS LAST, source"
  end

  def ids(latest: true, kind: nil, sort: :id, ascending: false, page: 1, per_page: 100, **filters)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid per_page" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    filter = ranked_conditions(latest, filters)
    params = filters.merge(limit: per_page, offset: (page - 1) * per_page)
    if kind.present?
      # ClickHouse parses backslash escapes in HTTP string parameters.
      params[:kind_hex] = kind.unpack1("H*")
      filter += " AND source IN (SELECT source FROM edges WHERE #{conditions(latest)} AND kind = unhex({kind_hex:String}))"
    end

    rows = query(<<~SQL, params)
      SELECT source FROM serving WHERE #{filter}
      ORDER BY #{ordering(sort, ascending)}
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
