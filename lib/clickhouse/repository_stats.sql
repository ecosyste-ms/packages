CREATE DICTIONARY dependents.repository_stats (
    id UInt64, stargazers_count Nullable(Int32), forks_count Nullable(Int32)
) PRIMARY KEY id
SOURCE(CLICKHOUSE(
    QUERY 'SELECT toUInt64(id) AS id, stargazers_count, forks_count FROM dependents.repository_counts FINAL'
    INVALIDATE_QUERY 'SELECT max(version) FROM dependents.repository_counts'
))
LAYOUT(HASHED_ARRAY())
LIFETIME(MIN 300 MAX 600);

SELECT dictGetOrNull('dependents.repository_stats', 'stargazers_count', toUInt64(1));
