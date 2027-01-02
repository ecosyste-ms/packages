class Api::V1::SearchController < Api::V1::ApplicationController
  include PackageSearchReads
  prepend_before_action :validate_search_parameters

  def validate_search_parameters
    %i[q registry ecosystem license critical released_within sort page per_page].each do |key|
      return invalid_search("Invalid #{key}") if params.key?(key) && !params[key].is_a?(String)
    end
    invalid_search("Invalid keywords") unless Array.wrap(params[:keywords]).all? { |word| word.is_a?(String) }
  end

  def index
    return head :not_acceptable unless request.format.json?

    load_package_search(max_pages: MAX_PAGE)
    return if performed?
    return invalid_search("Enter a search term or filter") if @filters.empty?

    registries = @facets[:registries].filter_map { |id, n| [@registries[id], n] if @registries[id] }.to_h
    facets = @facets.except(:total).merge(registries: registries, keywords: @suggestions)
    render json: { total: @facets[:total], results: @results.map { |row| package_summary(row) }, facets: facets }
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Registry not found" }, status: :not_found
  rescue ClickhouseReader::Busy
    no_store
    response.set_header("Retry-After", "2")
    render json: { error: "Too many concurrent searches" }, status: :too_many_requests
  rescue ClickhouseReader::Unavailable
    no_store
    render json: { error: "Package search is unavailable" }, status: :service_unavailable
  end

  def package_summary(row)
    registry = @registries[row["registry_id"]]
    package = @details[row["id"]]
    row.slice("id", "name", "ecosystem", "status").merge(
      registry: registry, description: package&.description, latest_release_number: package&.latest_release_number,
      dependent_packages_count: package&.dependent_packages_count,
      package_url: registry && api_v1_registry_package_url(registry_id: registry, id: row["name"])
    )
  end

  def invalid_search(message)
    render json: { error: message }, status: :bad_request
  end

  def missing_search_page
    render json: { error: "Page not found" }, status: :not_found
  end
end
