class ClickhousePackageSearch < ClickhouseReader
  SORTS = {
    "relevance" => nil,
    "rank" => "rank ASC",
    "dependent_packages_count" => "dependent_packages_count DESC",
    "dependent_repos_count" => "dependent_repos_count DESC",
    "latest_release_published_at" => "latest_release_published_at DESC",
    "first_release_published_at" => "first_release_published_at DESC",
    "downloads" => "downloads DESC",
    "stargazers_count" => "stargazers_count DESC",
    "name" => "key ASC"
  }.freeze
  RELEASE_WINDOWS = { "month" => 1.month, "year" => 1.year, "3years" => 3.years }.freeze
  FIELDS = "id, registry_id, ecosystem, name, key, cost"
  TERMS = <<~SQL.squish
    WITH unhex({term:String}) AS original, lowerUTF8(original) AS q,
         replaceAll(replaceAll(q, 'c++', 'cplusplus'), 'c#', 'csharp') AS words
  SQL

  def self.config_prefix
    "CLICKHOUSE_SEARCH"
  end

  def initialize(term, ecosystem: nil, registry_id: nil, keywords: [], license: nil,
                 critical: false, released_within: nil, sort: "relevance")
    @term = term.to_s.strip
    @params = { term: @term.unpack1("H*") }
    @filters = []
    if ecosystem.present?
      @params[:ecosystem] = ecosystem.strip.unpack1("H*")
      @filters << "ecosystem = lowerUTF8(unhex({ecosystem:String}))"
    end
    if registry_id
      @params[:registry] = Integer(registry_id)
      @filters << "registry_id = {registry:Int32}"
    end
    if license.present?
      @params[:license] = license.strip.unpack1("H*")
      @filters << "arrayExists(x -> lowerUTF8(x) = lowerUTF8(unhex({license:String})), licenses)"
    end
    @critical = critical
    @filters << "critical" if @critical
    @now = Time.current.utc
    @filters << recent_release(released_within) if released_within
    @order = SORTS.fetch(sort)
    @sort = sort
    @words = keywords.map(&:strip).reject(&:empty?).uniq.each_with_index.map do |word, i|
      @params[:"word#{i}"] = word.unpack1("H*")
      "lowerUTF8(unhex({word#{i}:String}))"
    end
    raise ArgumentError, "enter a search term or filter" if @term.empty? && @filters.empty? && @words.empty?
  end

  def recent_release(window)
    cutoff = @now - RELEASE_WINDOWS.fetch(window)
    "latest_release_published_at BETWEEN toDateTime64('#{cutoff.to_fs(:db)}', 6, 'UTC') AND toDateTime64('#{@now.to_fs(:db)}', 6, 'UTC')"
  end

  def autocomplete
    return [] if @term.empty?

    packages(<<~SQL)
      #{TERMS}
      SELECT id, registry_id, ecosystem, name, status FROM search_names
      WHERE startsWith(key, q) AND status = 'active' AND #{filters(:names)}
      ORDER BY cost, id LIMIT 10
    SQL
  end

  def results(limit: Pagy::DEFAULT[:limit], offset: 0)
    limit = Integer(limit)
    offset = Integer(offset)
    extra = case @sort
            when "name", "relevance" then ""
            when "downloads" then ", downloads, downloads_period"
            else ", #{@sort}"
            end
    columns = "#{FIELDS}#{extra}"
    order = "#{@order || ranking} NULLS LAST"
    order += ", #{ranking}" if @sort == "stargazers_count"
    order = "ORDER BY #{order}, id"
    # Each branch can supply the entire page. Apply the offset only after merging.
    top = "#{order} LIMIT #{offset + limit}" unless @critical || @term.empty?
    packages(<<~SQL)
      #{TERMS}
      SELECT id, registry_id, ecosystem, name, status#{extra}
      FROM (#{matches("#{columns}, 'active' AS status", "#{columns}, status", top: top)})
      #{order}
      LIMIT #{limit} OFFSET #{offset}
    SQL
  end

  def ranking
    return "cost" if @term.empty?

    # Lower cost ranks first. Name matches subtract from the popularity cost.
    # For "wordpress", johnpbloch/wordpress gets 5 points for the final path
    # segment and wordpress gets 6 for the exact name. All matching boosts add up.
    <<~SQL.squish
      cost
        - 5 * endsWith(key, concat('/', q))
        - 6 * (key = q)
        - 3 * startsWith(key, q)
        - 2 * hasAllTokens(key, q)
    SQL
  end

  def facets
    columns = "ecosystem, registry_id, licenses, critical, latest_release_published_at"
    windows = RELEASE_WINDOWS.keys.map { |key| "countIf(#{recent_release(key)}) AS recent_#{key}" }
    rows = self.class.query(<<~SQL, @params)
      #{TERMS}
      SELECT ecosystem, registry_id, count() AS n, countIf(critical) AS critical_count,
             #{windows.join(", ")},
             sumMap(licenses, arrayMap(x -> toUInt64(1), licenses)) AS licenses_count
      FROM (#{matches(columns)}) GROUP BY ecosystem, registry_id
    SQL
    counts = { total: 0, critical: 0, ecosystems: Hash.new(0), registries: Hash.new(0),
               licenses: Hash.new(0), released_within: Hash.new(0) }
    rows.each do |row|
      count = Integer(row.fetch("n"))
      counts[:total] += count
      counts[:critical] += Integer(row.fetch("critical_count"))
      counts[:ecosystems][row.fetch("ecosystem")] += count
      counts[:registries][Integer(row.fetch("registry_id"))] += count
      RELEASE_WINDOWS.each_key { |key| counts[:released_within][key] += Integer(row.fetch("recent_#{key}")) }
      add_counts(counts[:licenses], row.fetch("licenses_count"))
    end
    counts
  end

  def add_counts(counts, pair)
    names, values = pair
    names.each_with_index { |name, i| counts[name] += Integer(values[i]) if name.present? }
  end

  def keyword_counts
    exclude = @words.map { |word| "k != #{code(word)}" }
    rows = self.class.query(<<~SQL, @params)
      #{TERMS}
      SELECT joinGet('search_words', 'word', k) AS keyword, n FROM (
        SELECT k, count() AS n FROM (#{matches("codes", "arrayMap(x -> #{code('x')}, keywords) AS codes")})
        ARRAY JOIN codes AS k
        #{"WHERE #{exclude.join(' AND ')}" if exclude.any?}
        GROUP BY k ORDER BY n DESC, k LIMIT 10
      ) ORDER BY n DESC, keyword
    SQL
    rows.to_h { |row| [row.fetch("keyword"), Integer(row.fetch("n"))] }
  end

  def code(word)
    "joinGet('search_codes', 'code', #{word})"
  end

  def filters(source)
    conditions = @words.map do |word|
      source == :names ? "has(keywords, #{word})" : "has(codes, #{code(word)})"
    end
    (@filters + conditions).join(" AND ").presence || "1"
  end

  def text_match
    @term.empty? ? "1" : "hasAllTokens(doc, words)"
  end

  def matches(columns, name_columns = columns, top: nil)
    active = "SELECT #{columns} FROM search_ranked WHERE #{text_match} AND #{filters(:ranked)}"
    return active if @term.empty?

    # Count prefix matches only when they were absent from the full-text matches.
    names = <<~SQL
      SELECT #{name_columns} FROM search_names WHERE startsWith(key, q) AND #{filters(:names)}
        AND ((status = 'active' AND NOT hasAllTokens(doc, words)) OR (status != 'active' AND key = q))
    SQL
    return "#{active} UNION ALL #{names}" unless top

    "(#{active} #{top}) UNION ALL (#{names} #{top})"
  end

  def packages(sql)
    self.class.query(sql, @params).map do |row|
      row.merge("id" => Integer(row.fetch("id")))
    end
  end
end
