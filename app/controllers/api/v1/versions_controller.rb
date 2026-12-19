class Api::V1::VersionsController < Api::V1::ApplicationController
  include ClickhouseReads

  prepend_around_action :version_read_headers, only: :recent

  def version_read_headers(&block)
    @clickhouse_versions = clickhouse_enabled?("CLICKHOUSE_VERSIONS_REGISTRIES", params[:id])
    with_clickhouse_headers(@clickhouse_versions, &block)
  end

  def index
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:package_id], packages: @registry.packages.for_version_response)
    scope = @package.versions

    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.published_after(params[:published_after]) if params[:published_after].present?
    scope = scope.published_before(params[:published_before]) if params[:published_before].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?
    scope = scope.created_before(params[:created_before]) if params[:created_before].present?
    scope = scope.updated_before(params[:updated_before]) if params[:updated_before].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(sanitize_sort(Version, default: 'published_at'))
    else
      scope = scope.order('published_at DESC nulls last, created_at DESC')
    end

    @pagy, @versions = pagy_countless(scope)
    Version.preload_repository_tags(@versions)
    fresh_when [@package, *@versions], public: true
  end

  def show
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:package_id], packages: @registry.packages.for_version_response)
    @version = @package.versions.find_by_number!(params[:id])
    Version.preload_repository_tags([@version])
    fresh_when [@package, @version], public: true
  end

  def recent
    @registry = Registry.find_by_name!(params[:id])

    scope = @registry.versions.where("EXISTS (SELECT 1 FROM packages WHERE packages.id = versions.package_id)")

    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.published_after(params[:published_after]) if params[:published_after].present?
    scope = scope.published_before(params[:published_before]) if params[:published_before].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?
    scope = scope.created_before(params[:created_before]) if params[:created_before].present?
    scope = scope.updated_before(params[:updated_before]) if params[:updated_before].present?

    if (page = clickhouse_version_page(scope))
      @pagy, @versions = page
      response.headers["X-Source"] = "clickhouse"
    else
      if params[:sort].present? || params[:order].present?
        scope = scope.order(sanitize_sort(Version, default: 'published_at'))
      else
        scope = scope.order('published_at DESC nulls last, created_at DESC')
      end

      @pagy, @versions = pagy_countless(scope)
    end
    Version.preload_recent_packages(@versions)
    fresh_when [*@versions, *@versions.map(&:package)], public: true
  end

  def clickhouse_version_page(scope)
    return unless @clickhouse_versions

    pagy = Pagy::Countless.new(page: pagy_get_page({}), limit: pagy_get_limit({}))
    ClickhouseRegistryVersions.page(@registry, params, scope, pagy)
  rescue ClickhouseReader::Unavailable => error
    Rails.logger.warn("ClickHouse versions unavailable for registry #{@registry.id}: #{error.message}")
    nil
  end

  def version_numbers
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id], packages: @registry.packages.select(:id, :updated_at))
    if stale?(@package, public: true)
      numbers = @package.versions.pluck(:number)
      render json: numbers
    end
  end

  def codemeta
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:package_id])
    @version = @package.versions.find_by_number!(params[:id])
    fresh_when @version, public: true
  end

  def lookup
    integrity = Version.normalize_integrity(params)

    if integrity.blank?
      return render json: { error: 'Missing integrity parameter' }, status: :bad_request
    end

    scope = Version.where(integrity: integrity)
                   .includes(:dependencies, package: :registry)
                   .order('published_at DESC nulls last, created_at DESC, id DESC')

    @pagy, @versions = pagy_countless(scope)
    packages = @versions.map(&:package)
    stale_nested_version_response?(packages, records: [*@versions, *packages])
  end
end
