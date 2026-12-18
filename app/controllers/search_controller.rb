class SearchController < ApplicationController
  MAX_BYTES = 256
  MAX_KEYWORDS = 5

  def index
    return head :not_acceptable unless request.format.html? || request.format.all?
    return head :bad_request if %i[page per_page].any? { |key| params.key?(key) && !params[key].to_s.match?(/\A[1-9][0-9]*\z/) }

    @per_page = pagy_get_limit({})
    @term = params[:q].to_s.strip
    @ecosystem = params[:ecosystem].to_s.strip.presence
    @keywords = Array.wrap(params[:keywords]).map { |word| word.to_s.strip.downcase }.compact_blank.uniq
    registry = params[:registry].to_s.strip.presence
    return head :bad_request if @keywords.size > MAX_KEYWORDS || [@term, @ecosystem, registry, *@keywords].compact.any? { |value| value.bytesize > MAX_BYTES }
    return if @term.blank? && !@ecosystem && !registry && @keywords.empty?

    @registry = Registry.find_by_name!(registry) if registry
    search = ClickhousePackageSearch.new(@term, ecosystem: @ecosystem, registry_id: @registry&.id, keywords: @keywords)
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
