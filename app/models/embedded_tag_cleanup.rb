class EmbeddedTagCleanup < PackageIdBatches
  def process_range(low, high)
    Package.transaction do
      Package.connection.execute("SET LOCAL lock_timeout = '1s'")
      Package.connection.execute("SET LOCAL statement_timeout = '30s'")
      # Rebuild only the outer object. A jsonb cast can reject otherwise valid JSON values.
      Package.connection.update(Package.sanitize_sql_array([<<~SQL, low, high]))
        UPDATE packages p
        SET repo_metadata = (
          SELECT COALESCE(json_object_agg(key, value), '{}'::json)
          FROM json_each(p.repo_metadata) WHERE key <> 'tags'
        )
        WHERE p.id > ? AND p.id <= ?
          AND CASE WHEN json_typeof(p.repo_metadata -> 'tags') = 'array' THEN
            json_array_length(p.repo_metadata -> 'tags') = 0 OR (
              (p.repo_metadata -> 'id')::text = p.repository_id::text
              AND EXISTS (
                SELECT 1 FROM repositories r WHERE r.id = p.repository_id
                  AND (r.tags_synced_at IS NOT NULL OR EXISTS (
                    SELECT 1 FROM tags t WHERE t.repository_id = r.id
                  ))
              )
            )
          END
      SQL
    end
  end
end
