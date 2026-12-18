class SearchController < ApplicationController
  MAX_BYTES = 256
  MAX_KEYWORDS = 5

  def index
    return head :not_acceptable unless request.format.html? || request.format.all?
    return head :bad_request if %i[page per_page].any? { |key| params.key?(key) && !params[key].to_s.match?(/\A[1-9][0-9]*\z/) }

    @per_page = pagy_get_limit({})
    @sort = params[:sort].presence || "relevance"
    return head :bad_request unless ClickhousePackageSearch::SORTS.key?(@sort)
    return head :bad_request if params[:released_within].present? && !ClickhousePackageSearch::RELEASE_WINDOWS.key?(params[:released_within])
    return head :bad_request if params[:critical].present? && !%w[true false].include?(params[:critical])

    @term = params[:q].to_s.strip
    @ecosystem = params[:ecosystem].to_s.strip.presence
    @keywords = Array.wrap(params[:keywords]).map { |word| word.to_s.strip.downcase }.compact_blank.uniq
    registry = params[:registry].to_s.strip.presence
    @filters = {
      q: @term, registry: registry, ecosystem: @ecosystem, keywords: @keywords,
      license: params[:license].to_s.strip,
      released_within: params[:released_within], critical: params[:critical] == "true"
    }.compact_blank
    return head :bad_request if @keywords.size > MAX_KEYWORDS || @filters.values.flatten.any? { |value| value.to_s.bytesize > MAX_BYTES }
    return if @filters.empty?

    @filters[:sort] = @sort unless @sort == "relevance"
    @filters[:per_page] = @per_page if params.key?(:per_page)

    @registry = Registry.find_by_name!(registry) if registry
    options = @filters.except(:q, :registry, :per_page)
    search = ClickhousePackageSearch.new(@term, registry_id: @registry&.id, **options)
    @facets = search.facets
    @pagy = Pagy.new(count: @facets[:total], page: pagy_get_page({}), limit: @per_page)
    return head :not_found if @pagy.overflow?

    @results = search.results(limit: @pagy.limit, offset: @pagy.offset)
    @suggestions = @keywords.size < MAX_KEYWORDS && @results.any? ? search.keyword_counts : {}
    @registries = Registry.where(id: @facets[:registries].keys | @results.pluck("registry_id")).pluck(:id, :name).to_h
    @details = Package.where(id: @results.pluck("id")).select(:id, :description, :latest_release_number, :dependent_packages_count).index_by(&:id)
  rescue ClickhouseReader::Unavailable
    no_store
    @unavailable = true
    render :index, status: :service_unavailable
  end
end
