class ClickhouseRegistryPackages < ClickhouseReader
  REPOSITORY_SORTS = {
    "stargazers_count" => "dictGetOrNull('repository_stats', 'stargazers_count', toUInt64(id))",
    "forks_count" => "dictGetOrNull('repository_stats', 'forks_count', toUInt64(id))"
  }.freeze

  SORTS = %w[
    updated_at created_at downloads dependent_repos_count dependent_packages_count
    latest_release_published_at versions_count maintainers_count docker_downloads_count
    docker_dependents_count
  ].freeze

  def self.page(registry_id, params, pagy, html: false, names: false)
    sort = params[:sort].presence || "updated_at"
    if !names && REPOSITORY_SORTS.key?(sort)
      # New packages can precede the dictionary refresh. Keep them at the end.
      ClickhousePackageFeed.check!(repository_stats: true)
      sort = REPOSITORY_SORTS.fetch(sort)
    elsif !SORTS.include?(sort)
      return
    end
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
end
