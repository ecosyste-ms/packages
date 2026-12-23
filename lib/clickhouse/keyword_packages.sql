CREATE MATERIALIZED VIEW dependents.keyword_packages
REFRESH EVERY 5 MINUTE
ENGINE = MergeTree ORDER BY (registry_id, id)
SETTINGS allow_nullable_key = 1
AS SELECT registry_id, id, keywords, status, created_at, updated_at, downloads,
          dependent_repos_count, dependent_packages_count, latest_release_published_at,
          versions_count, maintainers_count, docker_downloads_count, docker_dependents_count,
          now() AS refreshed_at
FROM peerdb.packages FINAL
WHERE _peerdb_is_deleted = 0 AND notEmpty(keywords)
SETTINGS max_threads = 4, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.keyword_packages;
