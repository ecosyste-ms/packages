class ClickhousePackageSearch < ClickhouseReader
  FIELDS = "id, registry_id, ecosystem, name, key, cost"
  TERMS = <<~SQL.squish
    WITH unhex({term:String}) AS original, lowerUTF8(original) AS q,
         replaceAll(replaceAll(q, 'c++', 'cplusplus'), 'c#', 'csharp') AS words
  SQL

  def self.config_prefix
    "CLICKHOUSE_SEARCH"
  end

  def initialize(term, ecosystem: nil, registry_id: nil, keywords: [])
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
    @words = keywords.map(&:strip).reject(&:empty?).uniq.each_with_index.map do |word, i|
      @params[:"word#{i}"] = word.unpack1("H*")
      "lowerUTF8(unhex({word#{i}:String}))"
    end
    raise ArgumentError, "enter a search term or filter" if @term.empty? && @filters.empty? && @words.empty?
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
    packages(<<~SQL)
      #{TERMS}
      SELECT id, registry_id, ecosystem, name, status
      FROM (#{matches("#{FIELDS}, 'active' AS status", "#{FIELDS}, status")})
      ORDER BY #{ranking}, id
      LIMIT #{Integer(limit)} OFFSET #{Integer(offset)}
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
    rows = self.class.query(<<~SQL, @params)
      #{TERMS}
      SELECT ecosystem, registry_id, count() AS n FROM (#{matches("ecosystem, registry_id")})
      GROUP BY ecosystem, registry_id
    SQL
    ecosystems = Hash.new(0)
    registries = Hash.new(0)
    rows.each do |row|
      count = Integer(row.fetch("n"))
      ecosystems[row.fetch("ecosystem")] += count
      registries[Integer(row.fetch("registry_id"))] += count
    end
    { total: registries.values.sum, ecosystems: ecosystems, registries: registries }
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

  def matches(columns, name_columns = columns)
    active = "SELECT #{columns} FROM search_ranked WHERE #{text_match} AND #{filters(:ranked)}"
    return active if @term.empty?

    # Count prefix matches only when they were absent from the full-text matches.
    <<~SQL
      #{active}
      UNION ALL
      SELECT #{name_columns} FROM search_names WHERE startsWith(key, q) AND #{filters(:names)}
        AND ((status = 'active' AND NOT hasAllTokens(doc, words)) OR (status != 'active' AND key = q))
    SQL
  end

  def packages(sql)
    self.class.query(sql, @params).map do |row|
      row.merge("id" => Integer(row.fetch("id")))
    end
  end
end
