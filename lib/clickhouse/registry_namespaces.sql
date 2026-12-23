CREATE MATERIALIZED VIEW dependents.registry_namespaces
REFRESH EVERY 5 MINUTE
ENGINE = MergeTree ORDER BY (registry_id, position)
AS SELECT registry_id, namespace, packages_count,
          row_number() OVER (PARTITION BY registry_id ORDER BY packages_count DESC, namespace) AS position,
          count() OVER (PARTITION BY registry_id) AS total,
          now() AS refreshed_at
FROM (
    SELECT assumeNotNull(p.registry_id) AS registry_id, assumeNotNull(p.namespace) AS namespace, count() AS packages_count
    FROM peerdb.packages AS p FINAL
    WHERE _peerdb_is_deleted = 0 AND isNotNull(p.registry_id) AND isNotNull(p.namespace)
    GROUP BY registry_id, namespace
)
SETTINGS max_threads = 4, optimize_move_to_prewhere_if_final = 0;

SYSTEM WAIT VIEW dependents.registry_namespaces;
