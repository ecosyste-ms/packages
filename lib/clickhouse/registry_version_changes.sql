-- Keep deleted and moved IDs so they also suppress the old snapshot rows.
CREATE MATERIALIZED VIEW dependents.registry_version_changes
REFRESH AFTER 2 MINUTE
ENGINE = MergeTree ORDER BY id SETTINGS allow_nullable_key = 1
AS WITH ifNull((SELECT refreshed_at FROM dependents.registry_versions LIMIT 1), toDateTime(0)) AS snapshot_time
SELECT id, registry_id, created_at, updated_at, published_at, now() AS refreshed_at, snapshot_time AS snapshot_at,
       _peerdb_is_deleted = 0 AND isNotNull(registry_id)
           AND package_id IN (SELECT id FROM peerdb.packages FINAL WHERE _peerdb_is_deleted = 0) AS visible
FROM peerdb.versions FINAL
-- Allow an hour for in-flight inserts across the 27-hour snapshot lifetime.
PREWHERE _peerdb_version > 0 AND _peerdb_synced_at >= greatest(
    now() - INTERVAL 28 HOUR, snapshot_time - INTERVAL 1 HOUR
)
-- A successful refresh can have no changes. A NULL ID cannot shadow a version.
UNION ALL
SELECT NULL, NULL, now64(6), now64(6), NULL, now(), snapshot_time, false
SETTINGS max_threads = 2, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.registry_version_changes;
