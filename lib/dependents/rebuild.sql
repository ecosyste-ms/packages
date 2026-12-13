-- Use a frozen four-table clone and an empty destination database.
USE {build:Identifier};
SELECT throwIf(count() > 0, 'build database is not empty')
FROM system.tables WHERE database = currentDatabase();
SET max_threads = 6, max_insert_threads = 2, join_use_nulls = 0,
    max_bytes_before_external_group_by = 2000000000, max_bytes_before_external_sort = 2000000000;

CREATE TABLE catalog ENGINE = MergeTree ORDER BY id AS
SELECT p.id AS id, p.registry_id AS registry_id, p.name AS name, p.downloads AS downloads,
       p.latest_release_published_at AS released, lowerUTF8(ifNull(r.ecosystem, '')) AS eco,
       -- Unchanged TOASTed metadata can be absent from a replicated update.
       multiIf(eco = 'pypi', replaceRegexpAll(lowerUTF8(p.name), '[-_.]+', '-'),
               eco = 'swiftpm' AND match(p.name, '(?i)^github[.]com/[^/]+/[^/]+$'), lowerUTF8(p.name),
               '') AS alias_name
FROM (SELECT id, registry_id, name, downloads, latest_release_published_at
      FROM {snapshot:Identifier}.packages FINAL WHERE _peerdb_is_deleted = 0) AS p
LEFT JOIN (SELECT id, ecosystem FROM {snapshot:Identifier}.registries FINAL WHERE _peerdb_is_deleted = 0) AS r
ON p.registry_id = r.id;

CREATE TABLE names ENGINE = MergeTree ORDER BY (registry, spelling) AS
SELECT assumeNotNull(registry_id) AS registry, assumeNotNull(spelling_key) AS spelling,
       if(countIf(name = spelling_key) = 1, maxIf(id, name = spelling_key),
          if(count() = 1, max(id), 0)) AS match_id,
       countIf(name = spelling_key) = 1 AS exact
FROM catalog
ARRAY JOIN arrayDistinct([name, alias_name]) AS spelling_key
WHERE registry_id IS NOT NULL AND spelling_key != ''
GROUP BY registry, spelling;

CREATE TABLE edges (
    target Int64, source Int64, kind LowCardinality(Nullable(String)), current_edge UInt8
) ENGINE = MergeTree ORDER BY (target, source, kind) SETTINGS allow_nullable_key = 1;

INSERT INTO edges
WITH candidates AS (
    SELECT d.package_id AS linked, d.package_name AS requested, d.kind AS dep_kind,
           s.id AS src, s.registry_id AS registry, ifNull(v.latest, false) AS active,
           lowerUTF8(d.ecosystem) = s.eco AS same_ecosystem,
           multiIf(s.eco = 'pypi', replaceRegexpAll(lowerUTF8(d.package_name), '[-_.]+', '-'),
                   s.eco = 'cocoapods', arrayElement(splitByChar('/', ifNull(d.package_name, '')), 1),
                   s.eco = 'swiftpm' AND match(d.package_name, '(?i)^github[.]com/[^/]+/[^/]+$'), lowerUTF8(d.package_name),
                   '') AS canonical
    FROM (SELECT version_id, package_id, package_name, ecosystem, kind
          FROM {snapshot:Identifier}.dependencies FINAL WHERE _peerdb_is_deleted = 0) AS d
    INNER JOIN (SELECT id, package_id, latest FROM {snapshot:Identifier}.versions FINAL WHERE _peerdb_is_deleted = 0) AS v
        ON d.version_id = v.id
    INNER JOIN (SELECT id, registry_id, eco FROM catalog) AS s ON v.package_id = s.id
)
SELECT multiIf(c.linked IN (SELECT id FROM catalog), c.linked,
               c.same_ecosystem AND n.exact, n.match_id,
               c.same_ecosystem, a.match_id, 0) AS resolved,
       c.src, c.dep_kind, max(c.active)
FROM candidates AS c
LEFT JOIN names AS n ON c.registry = n.registry AND c.requested = n.spelling
LEFT JOIN names AS a ON c.registry = a.registry AND c.canonical = a.spelling
WHERE resolved > 0
GROUP BY resolved, c.src, c.dep_kind;

CREATE TABLE all_counts ENGINE = MergeTree ORDER BY id AS
SELECT p.id AS id, t.historical AS historical, t.current_count AS current_count
FROM catalog AS p LEFT JOIN (
    SELECT target, count() AS historical, countIf(active) AS current_count
    FROM (SELECT target, source, max(current_edge) AS active FROM edges GROUP BY target, source)
    GROUP BY target
) AS t ON p.id = t.target
SETTINGS optimize_aggregation_in_order = 1;

CREATE TABLE ranked ENGINE = MergeTree ORDER BY (target, source) AS
SELECT e.target AS target, e.source AS source, e.active AS current_edge,
       p.downloads AS downloads, p.released AS released, p.historical AS by_count
FROM (SELECT target, source, max(current_edge) AS active FROM edges GROUP BY target, source) AS e
INNER JOIN (SELECT id, downloads, released, historical FROM catalog INNER JOIN all_counts USING (id)) AS p
ON e.source = p.id
SETTINGS optimize_aggregation_in_order = 1, join_algorithm = 'full_sorting_merge';

SELECT throwIf(count() = 0 OR count() != uniqExact(id) OR count() != (SELECT count() FROM catalog)
               OR countIf(current_count > historical) > 0 OR sum(historical) != (SELECT count() FROM ranked)
               OR sum(current_count) != (SELECT sum(current_edge) FROM ranked), 'invalid dependent counts')
FROM all_counts;
