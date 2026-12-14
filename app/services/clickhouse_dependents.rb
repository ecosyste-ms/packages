class ClickhouseDependents
  class Unavailable < RuntimeError; end

  SORTS = {
    id: "source",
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

  def kinds(latest: true)
    rows = query(<<~SQL)
      SELECT kind, count() AS total
      FROM edges WHERE #{conditions(latest)}
      GROUP BY kind
    SQL
    rows.to_h { |row| [row.fetch("kind"), Integer(row.fetch("total"))] }
  end

  def ids(latest: true, kind: nil, sort: :id, page: 1, per_page: 100)
    raise ArgumentError, "invalid page" unless page.is_a?(Integer) && page.positive?
    raise ArgumentError, "invalid per_page" unless per_page.is_a?(Integer) && per_page.between?(1, 1000)

    filter = conditions(latest)
    params = { limit: per_page, offset: (page - 1) * per_page }
    if kind.present?
      # ClickHouse parses backslash escapes in HTTP string parameters.
      params[:kind_hex] = kind.unpack1("H*")
      filter += " AND source IN (SELECT source FROM edges WHERE #{filter} AND kind = unhex({kind_hex:String}))"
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

  def self.query(sql, params = {})
    connection = Faraday.new(url: ENV.fetch("CLICKHOUSE_URL")) do |http|
      http.request :authorization, :basic, ENV.fetch("CLICKHOUSE_USER"), ENV.fetch("CLICKHOUSE_PASSWORD")
      http.options.open_timeout = 2
      http.options.timeout = 5
    end
    response = connection.post do |request|
      request.headers["X-ClickHouse-Database"] = ENV.fetch("CLICKHOUSE_DATABASE")
      request.params["readonly"] = 1
      params.each { |key, value| request.params["param_#{key}"] = value }
      request.body = "#{sql} FORMAT JSON"
    end
    raise Unavailable, "ClickHouse returned HTTP #{response.status}" unless response.success?

    JSON.parse(response.body).fetch("data")
  rescue Faraday::Error, JSON::ParserError, KeyError => error
    raise Unavailable, error.class.name
  end
end
