WITH metrics AS (
    SELECT *,
        dictGetOrNull('repository_stats', 'stargazers_count', toUInt64(id)) AS stars,
        nullIf(dictGetOrNull('repository_stats', 'forks_count', toUInt64(id)), -1) AS forks,
        sumIf(downloads, eligible) OVER () > 0 AND {hackage:UInt8} = 0 AS use_downloads,
        if(use_downloads, downloads, dependent_repos_count) AS weight
    FROM ranking_inputs
), scores AS (
    SELECT id, revision, active,
        [downloads, dependent_repos_count, dependent_packages_count, stars, forks, docker_downloads_count] AS vals,
        [
            countIf(active) OVER (ORDER BY ifNull(downloads, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
            countIf(active) OVER (ORDER BY ifNull(dependent_repos_count, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
            countIf(active) OVER (ORDER BY ifNull(dependent_packages_count, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
            countIf(active) OVER (ORDER BY ifNull(stars, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
            countIf(active) OVER (ORDER BY ifNull(forks, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),
            countIf(active) OVER (ORDER BY ifNull(docker_downloads_count, -1) DESC RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING)
        ] AS above,
        sumIf(weight, eligible) OVER () AS total,
        sumIf(weight, active) OVER () AS available,
        sumIf(weight, active) OVER (
            ORDER BY weight DESC NULLS LAST, id
            ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
        ) AS prior,
        floor(total * 0.8 + 0.5) AS target
    FROM metrics
), percentiles AS (
    SELECT *,
        arrayMap((n, v) -> if(isNull(v), NULL, n / toFloat64({packages:UInt64}) * 100), above, vals) AS pct,
        arrayFilter((p, v) -> isNotNull(p) AND (p != 0 OR v != 0), pct, vals) AS valid,
        -- Compensated sum matches Array#sum, including rounding on ties.
        arrayFold((a, x) -> (
            a.1 + x,
            a.2 + if(abs(a.1) >= abs(x), (a.1 - (a.1 + x)) + x, (x - (a.1 + x)) + a.1)
        ), arrayMap(p -> assumeNotNull(p), valid), (0., 0.)) AS acc,
        if(empty(valid), 100., (acc.1 + acc.2) / length(valid)) AS mean,
        {packages:UInt64} >= 4000 AND ifNull(total, 0) > 0 AS classify,
        classify AND ifNull(available, 0) < ifNull(target, 0) AS unreachable
    FROM scores
)
SELECT id, revision,
       toJSONString(CAST((pct[1], pct[2], pct[3], pct[4], pct[5], pct[6], mean),
         'Tuple(downloads Nullable(Float64), dependent_repos_count Nullable(Float64),
                dependent_packages_count Nullable(Float64), stargazers_count Nullable(Float64),
                forks_count Nullable(Float64), docker_downloads_count Nullable(Float64), average Float64)')),
       if(classify AND NOT unreachable, active AND ifNull(prior, 0) <= target, NULL) AS critical,
       toUInt8(unreachable),
       (1 - dictHas('repository_stats', toUInt64(id)))
         + throwIf(arrayExists(v -> v < 0, vals), 'Negative ranking metric') AS missing
-- Match the export order before JSON formatting expands the rows.
FROM (SELECT * FROM percentiles ORDER BY id)
SETTINGS max_threads = 4, max_memory_usage = 8000000000,
         max_bytes_before_external_sort = 256000000, max_bytes_ratio_before_external_sort = 0
FORMAT TSV
