class ClickhouseRegistryPackages < ClickhouseReader
  SORTS = %w[
    updated_at created_at downloads dependent_repos_count dependent_packages_count
    latest_release_published_at versions_count maintainers_count docker_downloads_count
    docker_dependents_count
  ].freeze

  def self.page(registry_id, params, pagy, html: false, names: false)
    sort = params[:sort].presence || "updated_at"
    return unless SORTS.include?(sort)
    return if !html && params[:sort].blank? && params[:order].blank?

    direction = params[:order] == "asc" ? "ASC" : "DESC"
    bindings = { registry: registry_id, limit: pagy.limit + 1, offset: pagy.offset }
    filters = ["registry_id = {registry:Int32}"]
    unless html
      filters << "critical = true" if params[:critical].present?
      %w[created updated].each do |field|
        { "after" => ">", "before" => "<" }.each do |suffix, operator|
          key = "#{field}_#{suffix}"
          next if params[key].blank?

          value = timestamp(params[key])
          return unless value

          bindings[key] = value
          filters << "#{field}_at #{operator} {#{key}:DateTime64(6, 'UTC')}"
        end
      end
    end

    query(<<~SQL, bindings)
      SELECT #{names ? "id, name, updated_at" : "id, updated_at"} FROM registry_packages
      WHERE #{filters.join(" AND ")}
        AND throwIf(ifNull((SELECT refreshed_at FROM registry_packages LIMIT 1), toDateTime(0))
                    < now() - INTERVAL 5 MINUTE, 'Registry catalog is stale') = 0
      ORDER BY #{sort} #{direction} NULLS LAST, id
      LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL
  end

  def self.timestamp(value)
    return unless value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|\+00:00)?)?\z/)

    DateTime.iso8601(value.tr(" ", "T")).strftime("%F %T.%6N")
  rescue Date::Error
    nil
  end
end
