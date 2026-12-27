-- Expose only the load time of this dictionary to the read-only app.
CREATE VIEW dependents.repository_stats_health SQL SECURITY DEFINER AS
SELECT max(last_successful_update_time) AS loaded_at
FROM system.dictionaries
WHERE database = 'dependents' AND name = 'repository_stats'
  AND status IN ('LOADED', 'LOADED_AND_RELOADING') AND last_exception = '';
