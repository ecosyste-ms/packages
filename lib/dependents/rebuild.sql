INSERT INTO rebuild_data (section, target, source, kind, current_edge)
SELECT 'edges', target, source, kind, max(current_edge)
FROM rebuild_ranges GROUP BY target, source, kind
SETTINGS optimize_aggregation_in_order = 1, max_threads = 4, max_insert_threads = 1;

INSERT INTO rebuild_data (section, target, historical, current_count, registry_id, stored_count, counted_at)
SELECT 'counts', p.id, t.historical, t.current_count, p.registry_id, p.stored_count, now('UTC')
FROM rebuild_catalog AS p LEFT JOIN (
    SELECT target, count() AS historical, countIf(active) AS current_count
    FROM (SELECT target, source, max(current_edge) AS active FROM rebuild_data
          WHERE section = 'edges' GROUP BY target, source)
    GROUP BY target
) AS t ON p.id = t.target
SETTINGS optimize_aggregation_in_order = 1;

INSERT INTO rebuild_data (section, target, source, current_edge, downloads, released, by_count,
    created_at, updated_at, versions_count, maintainers_count, dependent_repos_count,
    docker_downloads_count, docker_dependents_count)
SELECT 'ranked', e.target, e.source, e.active, p.downloads, p.released, p.historical,
       p.created_at, p.updated_at, p.versions_count, p.maintainers_count, p.dependent_repos_count,
       p.docker_downloads_count, p.docker_dependents_count
FROM (SELECT target, source, max(current_edge) AS active FROM rebuild_data
      WHERE section = 'edges' GROUP BY target, source) AS e
INNER JOIN (SELECT id, downloads, released, historical, created_at, updated_at, versions_count,
                   maintainers_count, dependent_repos_count, docker_downloads_count, docker_dependents_count
            FROM rebuild_catalog
            INNER JOIN (SELECT target AS id, historical FROM rebuild_data WHERE section = 'counts') AS counts USING (id)) AS p
ON e.source = p.id
SETTINGS optimize_aggregation_in_order = 1, join_algorithm = 'full_sorting_merge';

SELECT throwIf(count() = 0 OR count() != uniqExact(target) OR count() != (SELECT count() FROM rebuild_catalog)
               OR countIf(current_count > historical) > 0 OR sum(historical) = 0
               OR sum(historical) != (SELECT count() FROM rebuild_data WHERE section = 'ranked')
               OR sum(current_count) != (SELECT sum(current_edge) FROM rebuild_data WHERE section = 'ranked'),
               'invalid dependent counts')
FROM rebuild_data WHERE section = 'counts';

OPTIMIZE TABLE rebuild_data FINAL;

-- A skipped merge can leave overlapping parts for each target lookup.
SELECT throwIf(count() != 3 OR uniqExact(partition) != 3, 'Incomplete dependents compaction')
FROM system.parts
WHERE database = currentDatabase() AND table = 'rebuild_data' AND active;
