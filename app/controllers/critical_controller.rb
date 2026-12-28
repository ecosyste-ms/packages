require 'matrix'

class CriticalController < ApplicationController
  include ClickhouseReads
  prepend_around_action :scatter_headers, only: :scatter

  def index
    scope = Package.critical.includes(:registry)

    @registry = Registry.find_by_name!(params[:registry]) if params[:registry]

    scope = scope.where(registry_id: @registry.id) if params[:registry]

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order(default: 'downloads'))
    else
      scope = scope.order('downloads DESC nulls last')
    end

    @pagy, page = pagy(scope)
    @packages = Package.cards_for_page(page)

    @registries = Package.critical.group(:registry).count.sort_by{|r, c| c}
  end

  def scatter_headers(&block)
    with_clickhouse_headers(clickhouse_enabled?("CLICKHOUSE_SCATTER_REGISTRIES", params[:registry] || "global"), &block)
  end

  def scatter
    @registry = Registry.find_by_name!(params[:registry]) if params[:registry]
    @comparison_field = params[:comparison_field].presence || 'dependent_repos_count'
    @valid_fields = ClickhouseDiscovery::FIELDS.keys
    unless @valid_fields.include?(@comparison_field)
      return render json: { error: 'Invalid comparison field' }, status: :bad_request
    end

    excluded = Registry.where(ecosystem: %w[puppet homebrew nuget docker]).pluck(:id)
    result = clickhouse_result do
      ClickhouseDiscovery.scatter(@registry, excluded, @comparison_field) if params[:sort].blank? && params[:order].blank?
    end
    if result
      @points, counts = result
      @registries = Registry.where(id: counts.keys).map { |r| [r, counts.fetch(r.id)] }
    else
      scope = Package.critical.where.not(registry_id: excluded).where('packages.downloads > 0')
      @registries = scope.group(:registry).count.to_a
      scope = scope.where(registry_id: @registry.id) if @registry
      packages = scope.order(package_sort_order(default: 'downloads')).limit(9000)
      @points = packages.select(:downloads, :dependent_repos_count, :dependent_packages_count, :docker_downloads_count,
                               :docker_dependents_count, :repo_metadata).filter_map do |pkg|
        value = case @comparison_field
                when "stargazers_count" then pkg.stargazers_count
                when "forks_count" then pkg.forks_count
                else pkg[@comparison_field]
                end
        [pkg.downloads, value] unless value.nil?
      end
    end
    @registries.sort_by! { |_, count| count }

    values = @points.reject { |_, y| y == 0 }
    if values.size >= 2
      x_values, y_values = values.transpose
      mean_x = x_values.sum / x_values.size
      mean_y = y_values.sum / y_values.size

      covariance = x_values.zip(y_values).sum { |x, y| (x - mean_x) * (y - mean_y) } / x_values.size
      std_x = Math.sqrt(x_values.sum { |x| (x - mean_x) ** 2 } / x_values.size)
      std_y = Math.sqrt(y_values.sum { |y| (y - mean_y) ** 2 } / y_values.size)

      @correlation_coefficient = (std_x > 0 && std_y > 0) ? (covariance / (std_x * std_y)) : nil
    else
      @correlation_coefficient = nil
    end
  end

  def sole_maintainers
    scope = Package.critical.where(maintainers_count: 1).active.with_issue_metadata.sole_maintainer.includes(:registry, :maintainers)

    @registry = Registry.find_by_name!(params[:registry]) if params[:registry]

    scope = scope.where(registry_id: @registry.id) if params[:registry]

    if params[:sort].present? || params[:order].present?
      scope = scope.order(package_sort_order(default: 'downloads'))
    else
      scope = scope.order_by_maintainer_count_asc.order('downloads DESC nulls last')
    end

    @pagy, @packages = pagy(scope)

    @registries = Package.critical.where(maintainers_count: 1).active.with_issue_metadata.sole_maintainer.group(:registry).count.sort_by{|r, c| c}
  end

  def maintainers
    @registry = Registry.find_by_name!(params[:registry]) if params[:registry]

    # Build critical package subquery instead of plucking IDs
    critical_package_subquery = Package.critical.active.select(:id)
    critical_package_subquery = critical_package_subquery.where(registry_id: @registry.id) if params[:registry]

    # Get maintainer IDs and their package counts using subquery
    maintainer_id_counts = Maintainership.where(package_id: critical_package_subquery)
                                        .group(:maintainer_id)
                                        .count

    # Load maintainers with registry
    # Test in console: Maintainer.where(id: maintainer_id_counts.keys).includes(:registry).limit(10)
    maintainer_scope = Maintainer.where(id: maintainer_id_counts.keys).includes(:registry)

    # Sort in database if by login
    if params[:sort] == 'login'
      maintainer_scope = maintainer_scope.order(login: params[:order] == 'asc' ? :asc : :desc)
    end

    @pagy, maintainers_list = pagy(maintainer_scope)

    # Load packages for this page of maintainers using subquery
    # Test in console: paginated_ids = maintainers_list.map(&:id); Package.joins(:maintainerships).where(maintainerships: { maintainer_id: paginated_ids }).where(id: critical_package_subquery).includes(:registry).to_a
    paginated_ids = maintainers_list.map(&:id)

    # Get maintainerships for these maintainers and critical packages
    maintainerships_map = Maintainership.where(maintainer_id: paginated_ids, package_id: critical_package_subquery)
                                       .group_by(&:maintainer_id)

    package_ids_to_load = maintainerships_map.values.flatten.map(&:package_id).uniq
    packages_hash = Package.where(id: package_ids_to_load).includes(:registry).index_by(&:id)

    # Build packages by maintainer
    packages_by_maintainer_id = {}
    maintainerships_map.each do |maintainer_id, maintainerships|
      packages_by_maintainer_id[maintainer_id] = maintainerships.map { |m| packages_hash[m.package_id] }.compact.uniq
    end

    # Build maintainer data
    @maintainers = maintainers_list.map do |maintainer|
      packages = packages_by_maintainer_id[maintainer.id] || []

      {
        login: maintainer.login || maintainer.uuid,
        name: maintainer.name,
        registry: maintainer.registry,
        packages_count: maintainer_id_counts[maintainer.id],
        packages: packages.map do |package|
          {
            name: package.name,
            ecosystem: package.ecosystem,
            downloads: package.downloads,
            dependent_repos_count: package.dependent_repos_count,
            dependent_packages_count: package.dependent_packages_count,
            registry_name: package.registry.name
          }
        end
      }
    end

    # Sort by packages_count if needed
    if params[:sort] != 'login'
      @maintainers.sort_by! { |m| -m[:packages_count] }
      @maintainers.reverse! if params[:order] == 'asc'
    end

    # Registry counts using subquery
    registry_counts = Maintainer.joins(:maintainerships)
                                .where(maintainerships: { package_id: Package.critical.active.select(:id) })
                                .group(:registry_id)
                                .distinct
                                .count(:id)

    registries_hash = Registry.where(id: registry_counts.keys).index_by(&:id)
    @registries = registry_counts.map { |registry_id, count| [registries_hash[registry_id], count] }
                                 .sort_by { |r, c| -c }
  end

  def permit_scatter_params
    params.permit(:comparison_field)
  end
end
