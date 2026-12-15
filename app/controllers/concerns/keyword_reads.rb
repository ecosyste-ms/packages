module KeywordReads
  include ClickhouseReads

  def keyword_read_headers(&block)
    registry = action_name.in?(%w[keyword keywords]) ? params[:id] : "global"
    @clickhouse_keywords = clickhouse_enabled?("CLICKHOUSE_KEYWORDS_REGISTRIES", registry)
    with_clickhouse_headers(@clickhouse_keywords, &block)
  end

  def read_keywords(active: false, source: "clickhouse")
    return unless @clickhouse_keywords

    result = yield ClickhouseKeywords.new(registry: @registry, keyword: @keyword, active: active)
    response.headers["X-Source"] = source if result
    result
  rescue ClickhouseReader::Unavailable => error
    Rails.logger.warn("ClickHouse keywords unavailable: #{error.message}")
    nil
  end

  def keyword_counts
    read_keywords(active: true) do |reader|
      counts = Rails.cache.fetch(["clickhouse_keyword_counts", @registry&.id], expires_in: 10.minutes) { reader.counts }
      counts = counts.reject { |word, _| word.blank? } unless @registry
      counts.presence
    end
  end

  def keyword_page(scope)
    read_keywords do |reader|
      pagy = Pagy::Countless.new(page: pagy_get_page({}), limit: pagy_get_limit({}))
      options = @registry ? {sort: params[:sort].presence || "updated_at", order: params[:order]} : {}
      page = reader.page(scope, pagy, **options)
      [*page, reader.related] if page
    end
  end
end
