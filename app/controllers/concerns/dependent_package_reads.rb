module DependentPackageReads
  extend ActiveSupport::Concern

  included do
    prepend_around_action :dependent_read_headers, if: -> { %w[dependent_packages dependent_package_kinds].include?(action_name) }
  end

  def dependent_read_headers
    override = %w[true false].include?(params[:clickhouse])
    response.headers["X-Source"] = "postgresql" if override || clickhouse_dependents?(params[:registry_id])
    yield
  ensure
    response.cache_control.replace(no_store: true) if override
  end

  def clickhouse_dependents?(registry_name = @registry.name)
    return true if params[:clickhouse] == "true"
    return false if params[:clickhouse] == "false"

    ENV.fetch("CLICKHOUSE_DEPENDENTS_REGISTRIES", "").split(",").any? do |entry|
      entry.strip == "*" || entry.strip.casecmp?(registry_name)
    end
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
    return if %i[created_after updated_after min_stars min_downloads].any? { |key| params[key].present? }

    if params[:sort].blank? && params[:order].blank?
      sort = html ? :latest_release_published_at : :id
    else
      return if params[:order] == "asc"
      return unless %w[downloads dependent_packages_count latest_release_published_at].include?(params[:sort])

      sort = params[:sort] == "latest_release_published_at" ? :release_nulls_last : params[:sort].to_sym
    end

    read_dependents do |reader, counts, latest|
      kinds = reader.kinds(latest: latest) if html || params[:kind].present?
      total = params[:kind].present? ? kinds.fetch(params[:kind], 0) : counts.fetch(latest ? :latest : :historical)
      pagy = Pagy.new(count: total, page: pagy_get_page({}), limit: pagy_get_limit({}))
      ids = if pagy.overflow? || total.zero?
        []
      else
        reader.ids(latest: latest, kind: params[:kind], sort: sort, page: pagy.page, per_page: pagy.limit)
      end
      [pagy, ids, kinds]
    end
  end

  def dependent_records(ids, *associations)
    by_id = Package.where(id: ids).includes(*associations).index_by(&:id)
    ids.filter_map { |id| by_id[id] }
  end
end
