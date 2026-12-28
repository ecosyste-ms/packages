class PackagesController < ApplicationController
  include DependentPackageReads
  include RegistryPackageReads

  def index
    @registry = Registry.find_by_name!(params[:registry_id])
    if (page = registry_package_page(html: true) { |scope| scope.for_cards })
      @pagy, @packages = page
      fresh_when @packages, public: true
      return
    end

    scope = @registry.packages

    if params[:keyword]
      scope = scope.keyword(params[:keyword])
    end
    
    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    else
      scope = scope.order('updated_at DESC')
    end

    @pagy, @packages = pagy_countless(scope.for_cards)
    fresh_when(@packages, public: true)
  end

  def recent_versions_data
    @registry = Registry.find_by_name!(params[:registry_id])
    @recent_versions = Rails.cache.fetch("registry_recent_versions_data:#{@registry.id}", expires_in: 1.day) do
      @registry.versions.where('published_at > ?', 1.month.ago.beginning_of_day).where('published_at < ?', 1.day.ago.end_of_day).group_by_day(:published_at).count
    end
    render json: @recent_versions
  end

  def show
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])
    @pagy, @versions = pagy_countless(@package.versions.order('published_at DESC, created_at DESC'))
    fresh_when(@package, public: true)
  end

  def dependent_packages
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])

    if (page = clickhouse_dependent_page(html: true))
      @dependent_sort = params[:sort].presence || (params[:order].present? ? "updated_at" : "latest_release_published_at")
      @dependent_sorts = ClickhouseDependents::SORTS.keys
      unless clickhouse_enabled?("CLICKHOUSE_DEPENDENT_REPOSITORY_REGISTRIES", @registry.name)
        @dependent_sorts -= %i[stargazers_count forks_count]
      end
      @pagy, ids, @kinds = page
      @dependent_packages = dependent_records(ids, scope: Package.for_cards.includes(:registry))
      fresh_when(etag: [@package, @kinds, @pagy.count, *@dependent_packages], public: true)
      return
    end

    if @package.dependent_packages_count.to_i > TopDependentPackage::THRESHOLD
      @kinds = nil
    elsif params[:latest] == 'false'
      @kinds = @package.dependent_package_kinds
    else
      @kinds = @package.latest_dependent_package_kinds
    end

    if TopDependentPackage.cacheable_request?(params) &&
       (cached = @package.top_dependent_packages.find_by(sort: params[:sort]))
      @pagy, page_ids = pagy_array(cached.dependent_ids)
      page_ids ||= []
      @dependent_packages = dependent_records(page_ids, scope: Package.for_cards.includes(:registry))
      response.headers["X-Source"] = "top_dependent_packages"
      fresh_when([cached, *@dependent_packages], public: true)
      return
    end

    if params[:latest] == 'false'
      scope = @package.dependent_packages(kind: params[:kind]).includes(:registry)
    else
      scope = @package.latest_dependent_packages(kind: params[:kind]).includes(:registry)
    end

    scope = scope.where("(repo_metadata ->> 'stargazers_count')::int >= ?", params[:min_stars].to_i) if params[:min_stars].present?
    scope = scope.where("downloads >= ?", params[:min_downloads].to_i) if params[:min_downloads].present?

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    else
      scope = scope.order('latest_release_published_at DESC')
    end

    @pagy, @dependent_packages = pagy_countless(scope.for_cards)
    fresh_when(@dependent_packages, public: true)
  end

  def maintainers
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])
    fresh_when(@package, public: true)
    @pagy, @maintainers = pagy_countless(@package.maintainerships.includes(maintainer: :registry))
  end

  def related_packages
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])

    scope = @package.related_packages.includes(:registry)
    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order)
    else
      scope = scope.order('latest_release_published_at DESC')
    end

    @pagy, @related_packages = pagy_countless(scope.for_cards)
    fresh_when(@related_packages, public: true)
  end

  def advisories
    @registry = Registry.find_by_name!(params[:registry_id])
    @package = find_package_with_normalization!(@registry, params[:id])
    fresh_when(@package, public: true)
  end

  def lookup
    unless params[:repository_url].present? || params[:purl].present? || params[:name].present?
      return render plain: 'Missing repository_url, purl or name parameter', status: :bad_request
    end

    if params[:repository_url].present?
      scope = Package.repository_url(params[:repository_url])
    elsif params[:purl].present?
      scope = lookup_by_purl(params[:purl])
    else
      params[:name] = "library/#{params[:name]}" if params[:ecosystem] == 'docker' && !params[:name].include?('/')
      ecosystem_class = params[:ecosystem].present? ? Ecosystem::Base.find(params[:ecosystem].to_s) : nil
      lookup_name = ecosystem_class&.normalized_package_name(params[:name]) || params[:name]
      scope = Package.all
      if params[:ecosystem].present?
        scope = scope.where(registry_id: Registry.for_ecosystem_lookup(params[:ecosystem]).select(:id))
      end
      @package = scope.find_by_name(params[:name]) if lookup_name != params[:name]
      scope = scope.where(name: lookup_name)
    end

    @package ||= scope.limit(1).take
    if @package.nil?
      raise ActiveRecord::RecordNotFound
    else
      redirect_to registry_package_path(@package.registry, @package)
    end
  end
end
