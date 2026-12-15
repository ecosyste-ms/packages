module RegistryPackageReads
  extend ActiveSupport::Concern
  include ClickhouseReads

  included do
    prepend_around_action :registry_read_headers, if: -> { %w[index names].include?(action_name) }
  end

  def registry_read_headers(&block)
    with_clickhouse_headers(clickhouse_registry_packages?, &block)
  end

  def clickhouse_registry_packages?
    if action_name == "names"
      clickhouse_enabled?("CLICKHOUSE_PACKAGE_NAMES_REGISTRIES", params[:id])
    else
      clickhouse_enabled?("CLICKHOUSE_PACKAGES_REGISTRIES", params[:registry_id])
    end
  end

  def registry_package_page(html: false)
    return unless clickhouse_registry_packages?
    return if html && params[:keyword]

    names = action_name == "names"
    return if names && %i[funding prefix postfix].any? { |filter| params[filter].present? }

    limit = pagy_get_limit(names ? {limit_max: 10_000} : {})
    pagy = Pagy::Countless.new(page: pagy_get_page({}), limit: limit)
    rows = ClickhouseRegistryPackages.page(@registry.id, params, pagy, html: html, names: names)
    return unless rows

    page = rows.first(pagy.limit)
    if names
      packages = page.map { |row| Package.instantiate(row) }
    else
      ids = page.map { |row| Integer(row.fetch("id")) }
      scope = @registry.packages.where(id: ids)
      scope = scope.includes(:registry, maintainers: :registry) unless html
      by_id = scope.index_by(&:id)
      return unless by_id.size == ids.size

      packages = by_id.values_at(*ids)
      # A newer timestamp could advance a client's cursor past unseen packages.
      if !html && (params[:sort].blank? || params[:sort] == "updated_at" || params[:updated_after].present? || params[:updated_before].present?)
        return unless packages.zip(page).all? { |package, row| package.updated_at.utc.strftime("%F %T.%6N") == row.fetch("updated_at") }
      end
    end

    response.headers["X-Source"] = "clickhouse"
    [pagy.finalize(rows.size), packages]
  rescue ClickhouseReader::Unavailable => error
    Rails.logger.warn("ClickHouse packages unavailable for registry #{@registry.id}: #{error.message}")
    nil
  end
end
