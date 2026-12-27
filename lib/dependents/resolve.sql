INSERT INTO rebuild_ranges
WITH '[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?' AS py_identifier,
     concat('^', py_identifier, '[[]', py_identifier, '(,', py_identifier, ')*[]]$') AS py_with_extras,
candidates AS (
    SELECT d.package_id AS linked, d.kind AS dep_kind,
           s.id AS src, s.registry_id AS registry, ifNull(v.latest, false) AS active,
           lowerUTF8(d.ecosystem) = s.eco AS same_ecosystem,
           -- PyPI extras select features of the same distribution.
           s.eco = 'pypi' AND match(d.package_name, py_with_extras) AS has_extras,
           if(has_extras, substringIndex(d.package_name, '[', 1), d.package_name) AS requested,
           multiIf(s.eco = 'pypi', replaceRegexpAll(lowerUTF8(requested), '[-_.]+', '-'),
                   s.eco = 'cocoapods', arrayElement(splitByChar('/', ifNull(d.package_name, '')), 1),
                   s.eco = 'swiftpm' AND match(d.package_name, '(?i)^github[.]com/[^/]+/[^/]+$'), lowerUTF8(d.package_name),
                   '') AS canonical
    FROM (SELECT version_id, package_id, package_name, ecosystem, kind
          FROM {snapshot:Identifier}.dependencies FINAL
          WHERE _peerdb_is_deleted = 0 AND id BETWEEN {low:Int64} AND {high:Int64}) AS d
    INNER JOIN rebuild_versions AS v
        ON d.version_id = v.id
    INNER JOIN (SELECT id, registry_id, eco FROM rebuild_catalog) AS s ON v.package_id = s.id
)
-- Older importers linked by ecosystem, even across registries.
SELECT multiIf((c.registry, c.linked) IN (SELECT registry_id, id FROM rebuild_catalog), c.linked,
               c.same_ecosystem AND n.exact, n.match_id,
               c.same_ecosystem, a.match_id, 0) AS resolved,
       c.src, c.dep_kind, max(c.active)
FROM candidates AS c
LEFT JOIN rebuild_names AS n ON c.registry = n.registry AND c.requested = n.spelling
LEFT JOIN rebuild_names AS a ON c.registry = a.registry AND c.canonical = a.spelling
WHERE resolved > 0 AND NOT (c.has_extras AND resolved = c.src)
GROUP BY resolved, c.src, c.dep_kind
SETTINGS max_threads = 10, max_block_size = 16384, max_bytes_before_external_group_by = 18000000000;
