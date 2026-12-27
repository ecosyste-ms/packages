CREATE MATERIALIZED VIEW dependents.registry_versions
REFRESH EVERY 1 DAY OFFSET 5 HOUR
(
    registry_id Int32, id Int64, created_at DateTime64(6), updated_at DateTime64(6),
    published_at Nullable(DateTime64(6)), refreshed_at DateTime,
    PROJECTION by_publication (SELECT * ORDER BY registry_id, published_at, created_at, id)
)
ENGINE = MergeTree ORDER BY (registry_id, updated_at, id)
SETTINGS allow_nullable_key = 1
AS SELECT assumeNotNull(v.registry_id) AS registry_id, id, created_at, updated_at, published_at,
          now() AS refreshed_at
FROM peerdb.versions AS v FINAL
WHERE _peerdb_is_deleted = 0 AND isNotNull(v.registry_id)
  AND package_id IN (SELECT id FROM peerdb.packages FINAL WHERE _peerdb_is_deleted = 0)
SETTINGS max_threads = 2, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.registry_versions;
