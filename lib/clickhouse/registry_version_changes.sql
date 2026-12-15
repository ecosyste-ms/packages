-- Keep deleted and moved IDs so they also suppress the old snapshot rows.
CREATE MATERIALIZED VIEW dependents.registry_version_changes
REFRESH AFTER 2 MINUTE
ENGINE = MergeTree ORDER BY id
AS SELECT id, registry_id, created_at, updated_at, published_at, _peerdb_synced_at AS synced_at,
          _peerdb_is_deleted = 0 AND isNotNull(registry_id)
              AND package_id IN (SELECT id FROM peerdb.packages FINAL WHERE _peerdb_is_deleted = 0) AS visible
FROM peerdb.versions FINAL
-- Overlap the snapshot to include batches that were in flight when it started.
PREWHERE _peerdb_version > 0 AND _peerdb_synced_at >= greatest(
    now() - INTERVAL 28 HOUR,
    ifNull((SELECT refreshed_at FROM dependents.registry_versions LIMIT 1), toDateTime(0)) - INTERVAL 15 MINUTE
)
SETTINGS max_threads = 2, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.registry_version_changes;
