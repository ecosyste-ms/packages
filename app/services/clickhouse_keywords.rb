class ClickhouseKeywords < ClickhouseReader
  FRESH = <<~SQL.squish.freeze
    throwIf(ifNull((SELECT refreshed_at FROM keyword_packages LIMIT 1), toDateTime(0))
            < now() - INTERVAL 10 MINUTE, 'Keyword catalog is stale') = 0
  SQL

  def initialize(registry: nil, keyword: nil, active: false)
    @filters = [FRESH]
    @bindings = {}
    if registry
      @filters << "registry_id = {registry:Int32}"
      @bindings[:registry] = registry.id
    end
    if keyword
      @filters << "has(keywords, unhex({keyword_hex:String}))"
      @bindings[:keyword_hex] = keyword.unpack1("H*")
    end
    @filters << "status = 'active'" if active
  end

  def counts
    rows = self.class.query(<<~SQL, @bindings)
      SELECT arrayJoin(keywords) AS word, count() AS total
      FROM keyword_packages WHERE #{@filters.join(" AND ")}
      GROUP BY word ORDER BY total DESC, word ASC COLLATE 'en_US' LIMIT 50000
    SQL
    pairs(rows)
  end

  def related
    rows = self.class.query(<<~SQL, @bindings)
      SELECT word, count() AS total
      FROM (SELECT keywords FROM keyword_packages WHERE #{@filters.join(" AND ")} ORDER BY id LIMIT 5000)
      ARRAY JOIN keywords AS word
      WHERE word != unhex({keyword_hex:String})
      GROUP BY word ORDER BY total DESC, word LIMIT 100
    SQL
    pairs(rows)
  end

  def pairs(rows)
    rows.map { |row| [row.fetch("word"), Integer(row.fetch("total"))] }
  end

  def page(scope, pagy, sort: nil, order: nil)
    return if sort && !ClickhouseRegistryPackages::SORTS.include?(sort)

    ordering = sort ? "#{sort} #{order == 'asc' ? 'ASC' : 'DESC'} NULLS LAST, id" : "id"

    rows = self.class.query(<<~SQL, @bindings.merge(limit: pagy.limit + 1, offset: pagy.offset))
      SELECT id FROM keyword_packages WHERE #{@filters.join(" AND ")}
      ORDER BY #{ordering}
      LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL
    return if rows.empty?

    ids = rows.map { |row| Integer(row.fetch("id")) }
    by_id = scope.where(id: ids).index_by(&:id)
    return unless by_id.size == ids.size

    [pagy.finalize(rows.size), by_id.values_at(*ids.first(pagy.limit))]
  end
end
