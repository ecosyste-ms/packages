CREATE MATERIALIZED VIEW dependents.registry_packages
REFRESH EVERY 2 MINUTE
ENGINE = MergeTree ORDER BY (registry_id, id)
AS SELECT
    assumeNotNull(registry_id) AS registry_id, id, name, created_at, updated_at, critical,
    downloads, dependent_repos_count, dependent_packages_count, latest_release_published_at,
    versions_count, maintainers_count, docker_downloads_count, docker_dependents_count,
    now() AS refreshed_at
FROM peerdb.packages FINAL
WHERE _peerdb_is_deleted = 0 AND isNotNull(registry_id)
SETTINGS max_threads = 4, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.registry_packages;
