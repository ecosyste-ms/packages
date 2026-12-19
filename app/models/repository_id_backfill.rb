class RepositoryIdBackfill < PackageIdBatches
  def process_range(low, high)
    Package.transaction do
      Package.connection.execute("SET LOCAL lock_timeout = '1s'")
      # Lock in ID order so a concurrent metadata refresh cannot leave a stale link.
      rows = Package.where(id: (low + 1)..high, repository_id: nil).order(:id).lock("FOR NO KEY UPDATE")
        .pluck(:id, Arel.sql("repo_metadata -> 'id'"))
      links = rows.select { |_, repo_id| Repository.valid_id?(repo_id) }.to_h
      next 0 if links.empty?

      Package.connection.update(Package.sanitize_sql_array([<<~SQL, links.to_json]))
        UPDATE packages SET repository_id = link.value::bigint
        FROM jsonb_each_text(?::jsonb) link
        WHERE packages.id = link.key::bigint AND packages.repository_id IS NULL
      SQL
    end
  end
end
