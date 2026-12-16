class ClickhouseNamespaces < ClickhouseReader
  def self.page(registry_id, page, limit)
    ClickhousePackageFeed.check!
    offset = (page - 1) * limit
    # Keep the total available even when the requested page is out of range.
    rows = query(<<~SQL, registry: registry_id, first: offset + 1, last: offset + limit)
      SELECT namespace, packages_count, total FROM registry_namespaces
      WHERE registry_id = {registry:Int32}
        AND (position = 1 OR position BETWEEN {first:UInt64} AND {last:UInt64})
        AND throwIf(refreshed_at < now() - INTERVAL 10 MINUTE, 'Namespace counts are stale') = 0
      ORDER BY position
    SQL
    return if rows.empty?

    pagy = Pagy.new(count: Integer(rows.first.fetch("total")), page: page, limit: limit)
    rows.shift if offset.positive?
    [pagy, rows.map { |row| [row.fetch("namespace"), Integer(row.fetch("packages_count"))] }]
  end
end
