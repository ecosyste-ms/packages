class Api::V1::PackagesController < Api::V1::ApplicationController
  include DependentPackageReads
  include RegistryPackageReads

  skip_before_action :reject_deep_pagination, only: [:index, :names], if: :clickhouse_registry_packages?
  skip_before_action :reject_deep_pagination, only: :dependent_packages, if: -> { clickhouse_dependents?(params[:registry_id]) }
  skip_before_action :set_cache_headers, only: [:ping, :ping_all, :bulk_ping, :bulk_lookup]
  skip_before_action :set_api_cache_headers, only: [:ping, :ping_all, :bulk_ping, :bulk_lookup]

  def index
    @registry = Registry.find_by_name!(params[:registry_id])
    if (page = registry_package_page { |scope| package_list_scope(scope) })
      @pagy, @packages = page
      return render_package_list
    end
    return reject_deep_pagination if params[:page].to_i > MAX_PAGE

    scope = @registry.packages
    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?

    scope = scope.created_before(params[:created_before]) if params[:created_before].present?
    scope = scope.updated_before(params[:updated_before]) if params[:updated_before].present?

    scope = scope.critical if params[:critical].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(package_list_scope(scope))
    render_package_list
  end

  def critical
    scope = Package.active.critical
    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?

    scope = scope.created_before(params[:created_before]) if params[:created_before].present?
    scope = scope.updated_before(params[:updated_before]) if params[:updated_before].present?

    scope = scope.with_funding if params[:funding].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(package_list_scope(scope))
    render_package_list(full_template: :index)
  end

  def critical_sole_maintainers
    scope = Package.critical.where(maintainers_count: 1).active.with_issue_metadata.sole_maintainer.includes(:registry, :maintainers)

    @registry = Registry.find_by_name(params[:registry]) if params[:registry]
    scope = scope.where(registry_id: @registry.id) if @registry

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order(default: 'downloads'))
    else
      scope = scope.order_by_maintainer_count_asc.order('downloads DESC nulls last')
    end

    @pagy, @packages = pagy_countless(scope)
    if stale_package_response?(@packages)
      render :critical_sole_maintainers
    end
  end

  def lookup
    unless params[:repository_url].present? || params[:purl].present? || params[:name].present?
      return render json: { error: 'Missing repository_url, purl or name parameter' }, status: :bad_request
    end

    scope = Package.all
    if params[:id].present?
      @registry = Registry.find_by_name!(params[:id])
      scope = @registry.packages
    end

    if params[:repository_url].present?
      scope = scope.repository_url(params[:repository_url]).or(scope.upstream_repository_url(params[:repository_url]))
      scope = scope.where(ecosystem: params[:ecosystem]) if params[:ecosystem].present?
    elsif params[:purl].present?
      unless params[:purl].is_a?(String)
        render json: { error: "purl must be a single string; use POST /api/v1/packages/bulk_lookup for multiple purls" }, status: :unprocessable_content and return
      end
      scope = lookup_by_purl(params[:purl])
      scope = scope.where(registry_id: @registry.id) if @registry
    else
      params[:name] = "library/#{params[:name]}" if params[:ecosystem] == 'docker' && !params[:name].include?('/')
      name = params[:name]
      ecosystem = @registry&.ecosystem || params[:ecosystem]
      name = name.downcase if ecosystem == 'nuget'
      if @registry.nil? && params[:ecosystem].present?
        scope = scope.where(registry_id: Registry.for_ecosystem_lookup(params[:ecosystem]).select(:id))
      end
      scope = scope.with_ecosystem_name(name, ecosystem)
      scope = scope.where(ecosystem: params[:ecosystem]) if params[:ecosystem].present?
    end

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(package_list_scope(scope))

    # if packages are not found, try to sync them
    if @packages.empty?
      if params[:purl].present?
        begin
          purl = Purl.parse(params[:purl])
          namespace_error = purl.validation_errors.grep(Purl::InvalidNamespaceError).first
          raise namespace_error if namespace_error && purl.namespace.nil?

          resolver = PurlLookupResolver.new(purl)
          name = resolver.package_name
          registries = Registry.where(id: resolver.registry_ids)
          registry = @registry ? registries.find_by(id: @registry.id) : registries.first
          if registry
            sync_name = registry.ecosystem_class&.normalized_package_name(name) || name
            registry.sync_package_async(sync_name)
          end
        rescue ArgumentError => e
          Rails.logger.error("ArgumentError in PURL parsing: #{e.message}")
          if e.message.include?("type is required")
            render json: { error: "Invalid PURL format (type is required): #{params[:purl]}" }, status: :unprocessable_content and return
          elsif e.message.downcase.include?('invalid')
            render json: { error: "Invalid PURL format: #{params[:purl]}" }, status: :unprocessable_content and return
          end
          raise e
        rescue Purl::ParseError, Purl::ValidationError => e
          Rails.logger.error("Purl error in PURL parsing: #{e.message}")
          render json: { error: "Invalid PURL format: #{params[:purl]}" }, status: :unprocessable_content and return
        end
      elsif params[:ecosystem].present? && params[:name].present?
        registry = Registry.for_ecosystem_lookup(params[:ecosystem]).take
        if registry
          sync_name = registry.ecosystem_class&.normalized_package_name(params[:name]) || params[:name]
          registry.sync_package_async(sync_name)
        end
      end
    end

    render_package_list
  end

  def bulk_lookup
    params[:compact] = "true" if params[:compact] == true
    if params[:purls].present? && Array(params[:purls]).length > 100
      render json: { error: "Maximum 100 PURLs allowed per request" }, status: :bad_request and return
    end

    if params[:repository_urls].present?
      @packages = Package.repository_url(params[:repository_urls]).limit(1000)
    elsif params[:purls].present?
      @packages = Package.purl(params[:purls]).limit(1000)
    else
      names = params[:names]
      if names.present?
        ecosystem_class = Ecosystem::Base.find(params[:ecosystem].to_s)
        names = Array(names).flat_map do |name|
          [name, ecosystem_class&.normalized_package_name(name) || name]
        end.uniq
      end
      @packages = Package.where(name: names)
      @packages = @packages.where(registry_id: Registry.for_ecosystem_lookup(params[:ecosystem]).select(:id)) if params[:ecosystem].present?
      @packages = @packages.limit(1000)
    end
    @packages = package_list_scope(@packages)
    @packages = @packages.where(ecosystem: params[:ecosystem]) if params[:ecosystem].present?
    return render :compact if params[:compact] == "true"

    PackageResponseTags.new(@packages).load if ENV["SHARED_PACKAGE_TAGS"] == "true"
  end

  def names
    @registry = Registry.find_by_name!(params[:id])
    if (page = registry_package_page)
      @pagy, @packages = page
      render json: @packages.pluck(:name) if stale?(@packages, public: true)
      return
    end
    return reject_deep_pagination if params[:page].to_i > MAX_PAGE

    scope = @registry.packages.select(:id, :name, :updated_at)
    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?
    scope = scope.created_before(params[:created_before]) if params[:created_before].present?
    scope = scope.updated_before(params[:updated_before]) if params[:updated_before].present?
    scope = scope.critical if params[:critical].present?
    scope = scope.with_funding if params[:funding].present?
    scope = scope.name_prefix(params[:prefix]) if params[:prefix].present?
    scope = scope.name_postfix(params[:postfix]) if params[:postfix].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(scope, limit_max: 10000)
    if stale?(@packages, public: true)
      render json: @packages.pluck(:name)
    end
  end

  def show
    @registry = Registry.find_by_name!(params[:registry_id])
    if params[:compact] == "true"
      @package = find_package_with_normalization!(@registry, params[:id], packages: @registry.packages.for_compact_response)
      fresh_when(etag: [:compact, @package], public: true)
    else
      @package = find_package_with_normalization!(@registry, params[:id])
      stale_package_response?([@package], records: @package)
    end
  end

  def dependent_packages
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])

    if (page = clickhouse_dependent_page)
      @pagy, ids = page
      @packages = dependent_records(ids, scope: package_list_scope)
      return render_dependent_packages(etag: [@package, @pagy.count, *@packages])
    end

    # Keep deep offsets away from PostgreSQL, including on ClickHouse failure.
    return reject_deep_pagination if params[:page].to_i > MAX_PAGE

    if TopDependentPackage.cacheable_request?(params) &&
       (cached = @package.top_dependent_packages.find_by(sort: params[:sort]))
      @pagy, page_ids = pagy_array(cached.dependent_ids)
      page_ids ||= []
      @packages = dependent_records(page_ids, scope: package_list_scope)
      response.headers['X-Source'] = 'top_dependent_packages'
      return render_dependent_packages([cached, *@packages])
    end

    if params[:latest] == 'false'
      scope = @package.dependent_packages(kind: params[:kind])
    else
      scope = @package.latest_dependent_packages(kind: params[:kind])
    end

    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?
    scope = scope.where("(repo_metadata ->> 'stargazers_count')::int >= ?", params[:min_stars].to_i) if params[:min_stars].present?
    scope = scope.where("downloads >= ?", params[:min_downloads].to_i) if params[:min_downloads].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(package_list_scope(scope))
    render_dependent_packages
  end

  def render_dependent_packages(records = @packages, etag: nil)
    if params[:include_requirements] == "true"
      @dependency_requirements = DependentPackageRequirements.new(@package).for_page(@packages, kind: params[:kind])
      etag = [etag || records, :dependency_requirements, @dependency_requirements.to_json]
    end
    render_package_list(records, etag: etag)
  end

  def dependent_package_kinds
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])

    @kinds = read_dependents { |reader, _, latest| reader.kinds(latest: latest) }
    if @kinds
      render json: @kinds if stale?(etag: [@package, @kinds], public: true)
      return
    end

    if params[:latest] == 'false'
      @kinds = @package.dependent_package_kinds
    else
      @kinds = @package.latest_dependent_package_kinds
    end

    if stale?(@package, public: true)
      render json: @kinds
    end
  end

  def related_packages
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])

    scope = @package.related_packages

    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    end

    @pagy, @packages = pagy_countless(package_list_scope(scope))
    render_package_list
  end

  def ping
    @registry = Registry.find_by_name!(params[:registry_id])
    name = params[:id]
    packages = @registry.packages.for_ping
    @package = packages.find_by_name(name)
    sync_name = @registry.ecosystem_class&.normalized_package_name(name) || name

    if @package.nil? && sync_name != name
      @package = packages.find_by_name(sync_name)
    end

    if @package && npm_update_ping?
      @package.sync_npm_change_async
    elsif @package
      @package.sync_async
      @package.refresh_repo_metadata_if_stale if request.user_agent&.include?('repos.ecosyste.ms')
      @package.update_advisories_async if request.user_agent&.include?('advisories.ecosyste.ms')
    else
      @registry.sync_package_async(sync_name)
    end
    render json: { message: 'pong' }
  end

  def npm_update_ping?
    token = ENV['NPM_UPDATE_STREAM_TOKEN']
    token.present? && @registry.name.casecmp?('npmjs.org') && @registry.ecosystem.casecmp?('npm') &&
      ActiveSupport::SecurityUtils.secure_compare(token, request.headers['X-Npm-Update-Token'].to_s)
  end

  def bulk_ping
    return head :forbidden unless request.user_agent&.include?('repos.ecosyste.ms')

    repositories = params[:repositories]
    unless repositories.is_a?(Array) && repositories.size.between?(1, 100) && repositories.all? { |repo|
      repo.is_a?(ActionController::Parameters) && Repository.valid_id?(repo[:repository_id]) &&
        repo[:repository_url].is_a?(String) && repo[:repository_url].present?
    }
      return render json: { error: 'Expected 1 to 100 repository IDs and URLs' }, status: :bad_request
    end

    RepositoryRefresh.bulk_ping(repositories)
    render json: { message: 'pong' }
  end

  def ping_all
    unless params[:repository_url].nil?
      repos = request.user_agent&.include?('repos.ecosyste.ms')
      packages = RepositoryRefresh.packages_for_ping(params[:repository_url], repos && params[:repository_id])
      packages.for_ping.limit(1000).each do |package|
        package.sync_async
        package.refresh_repo_metadata_if_stale if repos
        package.update_advisories_async if request.user_agent&.include?('advisories.ecosyste.ms')
      end
    end

    render json: { message: 'pong' }
  end

  def latest_version
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id], packages: @registry.packages.for_version_response)
    @version = @package.latest_version
    raise ActiveRecord::RecordNotFound, "No versions found" unless @version
    Version.preload_repository_tags([@version])
    fresh_when [@package, @version], public: true
  end

  def codemeta
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])
    fresh_when @package, public: true
  end
end
