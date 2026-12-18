-- Build once in an empty search namespace. Keyword codes belong to this snapshot.
SELECT throwIf(fromUnixTimestamp64Nano(max(version)) < now() - INTERVAL 15 MINUTE, 'stale repository counts')
FROM dependents.repository_counts;

-- Trigger lazy dictionary loading before checking its last successful refresh.
SELECT dictHas('dependents.repository_stats', toUInt64(1));
SELECT throwIf(loaded_at < now() - INTERVAL 15 MINUTE, 'stale repository dictionary')
FROM dependents.repository_stats_health;

CREATE TABLE packages_search.search_names (
    id Int64, registry_id Int32, ecosystem LowCardinality(String), name String,
    key String, status LowCardinality(String), cost Float32,
    licenses Array(String), critical Bool,
    latest_release_published_at Nullable(DateTime64(6)), first_release_published_at Nullable(DateTime64(6)),
    dependent_packages_count Nullable(Int32), dependent_repos_count Nullable(Int32),
    downloads Nullable(Int64), downloads_period LowCardinality(String), stargazers_count Nullable(Int32),
    rank Nullable(Float64),
    keywords Array(String) CODEC(ZSTD(1)), doc String CODEC(ZSTD(1))
) ENGINE = MergeTree ORDER BY (key, id);

INSERT INTO packages_search.search_names
SELECT id, assumeNotNull(registry_id), lowerUTF8(ifNull(ecosystem, '')), assumeNotNull(name),
       lowerUTF8(assumeNotNull(name)), assumeNotNull(status),
       (3 * log(0.01 + ifNull(rank, 100))
        - 2 * log1p(greatest(ifNull(dependent_packages_count, 0), 0))
        - log1p(greatest(ifNull(dependent_repos_count, 0), 0))) / 2,
       arrayDistinct(arrayFilter(x -> notEmpty(x), normalized_licenses)),
       ifNull(critical, false), latest_release_published_at, first_release_published_at,
       dependent_packages_count, dependent_repos_count, downloads, ifNull(downloads_period, ''),
       dictGetOrNull('dependents.repository_stats', 'stargazers_count', toUInt64(id)),
       JSONExtract(ifNull(rankings, '{}'), 'average', 'Nullable(Float64)') AS rank,
       arrayDistinct(arrayFilter(x -> notEmpty(x), arrayMap(x -> lowerUTF8(trimBoth(x)), keywords))),
       replaceAll(replaceAll(lowerUTF8(concat(assumeNotNull(name), ' ', leftUTF8(arrayStringConcat(keywords, ' '), 256),
           ' ', leftUTF8(ifNull(description, ''), 512))), 'c++', 'cplusplus'), 'c#', 'csharp')
FROM peerdb.packages FINAL
WHERE _peerdb_is_deleted = 0 AND isNotNull(registry_id) AND notEmpty(name)
  AND status IN ('active', 'deprecated', 'abandoned', 'discontinued')
SETTINGS max_threads = 4, max_insert_threads = 1, max_bytes_before_external_sort = 750000000, optimize_move_to_prewhere_if_final = 0;

OPTIMIZE TABLE packages_search.search_names FINAL;

CREATE TABLE packages_search.search_codes (word String, code UInt32) ENGINE = Join(ANY, LEFT, word);
INSERT INTO packages_search.search_codes
SELECT word, toUInt32(row_number() OVER (ORDER BY n DESC, word))
FROM (SELECT arrayJoin(keywords) AS word, count() AS n FROM packages_search.search_names GROUP BY word)
SETTINGS max_threads = 4;

CREATE TABLE packages_search.search_words (code UInt32, word String) ENGINE = Join(ANY, LEFT, code);
INSERT INTO packages_search.search_words SELECT code, word FROM packages_search.search_codes;

CREATE TABLE packages_search.search_ranked (
    id Int64, registry_id Int32, ecosystem LowCardinality(String), name String, key String,
    cost Float32, codes Array(UInt32), doc String CODEC(ZSTD(1)),
    licenses Array(String), critical Bool,
    latest_release_published_at Nullable(DateTime64(6)), first_release_published_at Nullable(DateTime64(6)),
    dependent_packages_count Nullable(Int32), dependent_repos_count Nullable(Int32),
    downloads Nullable(Int64), downloads_period LowCardinality(String), stargazers_count Nullable(Int32),
    rank Nullable(Float64),
    INDEX words doc TYPE text(tokenizer = splitByNonAlpha)
) ENGINE = MergeTree ORDER BY (cost, id);

INSERT INTO packages_search.search_ranked
SELECT id, registry_id, ecosystem, name, key, cost,
       arrayMap(word -> joinGet('packages_search.search_codes', 'code', word), keywords), doc,
       licenses, critical, latest_release_published_at, first_release_published_at,
       dependent_packages_count, dependent_repos_count, downloads, downloads_period, stargazers_count, rank
FROM packages_search.search_names WHERE status = 'active'
SETTINGS max_threads = 4, max_insert_threads = 1, max_bytes_before_external_sort = 750000000;

OPTIMIZE TABLE packages_search.search_ranked FINAL;

SELECT throwIf(count(stargazers_count) = 0, 'missing search star counts')
FROM packages_search.search_ranked;
