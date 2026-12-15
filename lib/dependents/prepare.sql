CREATE TABLE rebuild_catalog ENGINE = MergeTree ORDER BY id AS
SELECT p.id AS id, p.registry_id AS registry_id, p.name AS name, p.downloads AS downloads,
       p.created_at, p.updated_at, p.versions_count, p.maintainers_count, p.dependent_repos_count,
       p.docker_downloads_count, p.docker_dependents_count,
       p.dependent_packages_count AS stored_count,
       p.latest_release_published_at AS released, lowerUTF8(ifNull(r.ecosystem, '')) AS eco,
       -- Unchanged TOASTed metadata can be absent from a replicated update.
       multiIf(eco = 'pypi', replaceRegexpAll(lowerUTF8(p.name), '[-_.]+', '-'),
               eco = 'swiftpm' AND match(p.name, '(?i)^github[.]com/[^/]+/[^/]+$'), lowerUTF8(p.name),
               '') AS alias_name
FROM (SELECT id, registry_id, name, downloads, latest_release_published_at, dependent_packages_count,
             created_at, updated_at, versions_count, maintainers_count, dependent_repos_count,
             docker_downloads_count, docker_dependents_count
      FROM {snapshot:Identifier}.packages FINAL WHERE _peerdb_is_deleted = 0) AS p
LEFT JOIN (SELECT id, ecosystem FROM {snapshot:Identifier}.registries FINAL WHERE _peerdb_is_deleted = 0) AS r
ON p.registry_id = r.id;

CREATE TABLE rebuild_names ENGINE = MergeTree ORDER BY (registry, spelling) AS
SELECT assumeNotNull(registry_id) AS registry, assumeNotNull(spelling_key) AS spelling,
       if(countIf(name = spelling_key) = 1, maxIf(id, name = spelling_key),
          if(count() = 1, max(id), 0)) AS match_id,
       countIf(name = spelling_key) = 1 AS exact
FROM rebuild_catalog
ARRAY JOIN arrayDistinct([name, alias_name]) AS spelling_key
WHERE registry_id IS NOT NULL AND spelling_key != ''
GROUP BY registry, spelling;

CREATE TABLE rebuild_ranges (
    target Int64, source Int64, kind LowCardinality(Nullable(String)), current_edge UInt8
) ENGINE = MergeTree ORDER BY (target, source, kind) SETTINGS allow_nullable_key = 1;

CREATE TABLE rebuild_versions ENGINE = MergeTree ORDER BY id AS
SELECT id, package_id, latest FROM {snapshot:Identifier}.versions FINAL WHERE _peerdb_is_deleted = 0;

CREATE TABLE rebuild_data (
    section Enum8('edges' = 1, 'counts' = 2, 'ranked' = 3),
    target Int64, source Int64, kind LowCardinality(Nullable(String)), current_edge UInt8,
    historical UInt64, current_count UInt64, downloads Nullable(Int64),
    created_at DateTime64(6), updated_at DateTime64(6), versions_count Int32,
    maintainers_count Nullable(Int32), dependent_repos_count Nullable(Int32),
    docker_downloads_count Nullable(Int64), docker_dependents_count Nullable(Int32),
    released Nullable(DateTime64(6)), by_count UInt64, source_name Nullable(String),
    registry_id Nullable(Int32), stored_count Nullable(Int32), counted_at DateTime('UTC')
) ENGINE = MergeTree PARTITION BY section ORDER BY (section, target, source, kind)
SETTINGS allow_nullable_key = 1;
