module PackageSearchReads
  MAX_BYTES = 256
  MAX_KEYWORDS = 5

  def load_package_search(max_pages: nil)
    return invalid_search("page and per_page must be positive integers") if %i[page per_page].any? { |key| params.key?(key) && !params[key].to_s.match?(/\A[1-9][0-9]*\z/) }

    @per_page = pagy_get_limit({})
    @sort = params[:sort].presence || "relevance"
    return invalid_search("Invalid sort") unless ClickhousePackageSearch::SORTS.key?(@sort)
    return invalid_search("Invalid released_within") if params[:released_within].present? && !ClickhousePackageSearch::RELEASE_WINDOWS.key?(params[:released_within])
    return invalid_search("Invalid critical") if params[:critical].present? && !%w[true false].include?(params[:critical])

    @term = params[:q].to_s.strip
    @ecosystem = params[:ecosystem].to_s.strip.presence
    @keywords = Array.wrap(params[:keywords]).map { |word| word.to_s.strip.downcase }.compact_blank.uniq
    registry = params[:registry].to_s.strip.presence
    @filters = {
      q: @term, registry: registry, ecosystem: @ecosystem, keywords: @keywords,
      license: params[:license].to_s.strip,
      released_within: params[:released_within], critical: params[:critical] == "true"
    }.compact_blank
    return invalid_search("Use up to five keywords and at most 256 bytes per value") if @keywords.size > MAX_KEYWORDS || @filters.values.flatten.any? { |value| value.to_s.bytesize > MAX_BYTES }
    return if @filters.empty?

    @filters[:sort] = @sort unless @sort == "relevance"
    @filters[:per_page] = @per_page if params.key?(:per_page)

    @registry = Registry.find_by_name!(registry) if registry
    options = @filters.except(:q, :registry, :per_page)
    search = ClickhousePackageSearch.new(@term, registry_id: @registry&.id, **options)
    cache = PackageSearchCache.new(@term, @registry&.id, options.except(:sort))
    @facets = cache.fetch(:facets) { search.facets }
    pagination = Pagy.new(count: @facets[:total], page: pagy_get_page({}), limit: @per_page, max_pages: max_pages)
    return missing_search_page if pagination.overflow?

    @results = []
    @suggestions = {}
    if @facets[:total].positive?
      @results = cache.fetch(:results, @sort, pagination.limit, pagination.offset) do
        search.results(limit: pagination.limit, offset: pagination.offset)
      end
      if @keywords.size < MAX_KEYWORDS && @results.any?
        @suggestions = cache.fetch(:keywords) { search.keyword_counts }
      end
    end
    @registries = Registry.where(id: @facets[:registries].keys | @results.pluck("registry_id")).pluck(:id, :name).to_h
    @details = Package.where(id: @results.pluck("id")).select(:id, :description, :latest_release_number, :dependent_packages_count).index_by(&:id)
    @pagy = pagination
  end
end
