module DependentPackageReads
  extend ActiveSupport::Concern

  included do
    prepend_around_action :dependent_read_headers, if: -> { %w[dependent_packages dependent_package_kinds].include?(action_name) }
  end

  include ClickhouseReads

  def dependent_read_headers(&block)
    with_clickhouse_headers(clickhouse_dependents?(params[:registry_id]), &block)
  end

  def clickhouse_dependents?(registry_name = @registry.name)
    clickhouse_enabled?("CLICKHOUSE_DEPENDENTS_REGISTRIES", registry_name)
  end

  def read_dependents
    return unless clickhouse_dependents?

    reader = ClickhouseDependents.new(@package.id)
    counts = reader.counts
    return unless counts

    result = yield reader, counts, params[:latest] != "false"
    response.headers["X-Source"] = "clickhouse"
    result
  rescue ClickhouseDependents::Unavailable => error
    Rails.logger.warn("ClickHouse dependents unavailable for package #{@package.id}: #{error.message}")
    nil
  end

  def clickhouse_dependent_page(html: false)
    return if params[:kind].present? && !params[:kind].is_a?(String)
    return if %i[created_after updated_after min_downloads].any? { |key| params[key].present? }
    min_stars = params[:min_stars].presence
    return if min_stars && !min_stars.is_a?(String)
    min_stars = min_stars&.to_i
    if min_stars || %w[stargazers_count forks_count].include?(params[:sort])
      return unless clickhouse_enabled?("CLICKHOUSE_DEPENDENT_REPOSITORY_REGISTRIES", @registry.name)
    end

    if params[:sort].blank? && params[:order].blank?
      sort = html ? :latest_release_published_at : :id
    else
      return if params[:order] == "asc"
      return unless %w[downloads dependent_packages_count latest_release_published_at stargazers_count forks_count].include?(params[:sort])

      sort = params[:sort] == "latest_release_published_at" ? :release_nulls_last : params[:sort].to_sym
    end

    read_dependents do |reader, counts, latest|
      kinds = reader.kinds(latest: latest, min_stars: min_stars) if html || params[:kind].present?
      total = if params[:kind].present?
        kinds.fetch(params[:kind], 0)
      elsif min_stars
        reader.filtered_count(latest: latest, min_stars: min_stars)
      else
        counts.fetch(latest ? :latest : :historical)
      end
      pagy = Pagy.new(count: total, page: pagy_get_page({}), limit: pagy_get_limit({}))
      ids = if pagy.overflow? || total.zero?
        []
      else
        reader.ids(latest: latest, kind: params[:kind], sort: sort, min_stars: min_stars,
                   page: pagy.page, per_page: pagy.limit)
      end
      [pagy, ids, kinds]
    end
  end

  def dependent_records(ids, *associations)
    by_id = Package.where(id: ids).includes(*associations).index_by(&:id)
    ids.filter_map { |id| by_id[id] }
  end
end
