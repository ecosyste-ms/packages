class ClickhouseRegistryVersions < ClickhouseReader
  DATES = %w[published created updated].freeze

  def self.page(registry, params, scope, pagy)
    sort = params[:sort].presence || "published_at"
    return unless %w[published_at created_at updated_at].include?(sort)

    filters = ["registry_id = {registry:Int32}"]
    bindings = {registry: registry.id, limit: pagy.limit + 1, offset: pagy.offset}
    DATES.each do |field|
      {"after" => ">", "before" => "<"}.each do |suffix, operator|
        key = "#{field}_#{suffix}"
        next if params[key].blank?

        value = timestamp(params[key])
        return unless value

        bindings[key] = value
        filters << "#{field}_at #{operator} {#{key}:DateTime64(6, 'UTC')}"
      end
    end
    return if filters.one?

    order = if params[:sort].blank? && params[:order].blank?
      "published_at DESC NULLS LAST, created_at DESC"
    else
      "#{sort} #{params[:order] == 'asc' ? 'ASC' : 'DESC'} NULLS LAST"
    end
    rows = query(<<~SQL, bindings)
      WITH ifNull((SELECT refreshed_at FROM registry_versions LIMIT 1), toDateTime(0)) AS snapshot_time
      SELECT id, updated_at FROM (
        SELECT id, registry_id, created_at, updated_at, published_at FROM registry_versions
        WHERE id NOT IN (SELECT id FROM registry_version_changes WHERE id IS NOT NULL)
        UNION ALL
        SELECT assumeNotNull(id) AS id, registry_id, created_at, updated_at, published_at FROM registry_version_changes
        WHERE visible
      )
      WHERE #{filters.join(" AND ")}
        AND throwIf(snapshot_time < now() - INTERVAL 27 HOUR, 'Version snapshot is stale') = 0
        AND throwIf(snapshot_time != (SELECT snapshot_at FROM registry_version_changes LIMIT 1),
                    'Version snapshot changed') = 0
        AND throwIf(ifNull((SELECT refreshed_at FROM registry_version_changes LIMIT 1), toDateTime(0))
                    < now() - INTERVAL 5 MINUTE, 'Version changes are stale') = 0
      ORDER BY #{order}, id
      LIMIT {limit:UInt64} OFFSET {offset:UInt64}
    SQL

    return if rows.empty?

    ids = rows.map { |row| Integer(row.fetch("id")) }
    versions = scope.where(id: ids).index_by(&:id).values_at(*ids)
    # A changed version could advance the client's cursor past unseen rows.
    versions.zip(rows).each do |version, row|
      return unless version && version.updated_at.utc.strftime("%F %T.%6N") == row.fetch("updated_at")
    end

    [pagy.finalize(rows.size), versions.first(pagy.limit)]
  end
end
