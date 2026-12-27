SELECT DISTINCT version_id
FROM peerdb.dependencies FINAL
WHERE _peerdb_is_deleted = 0 AND package_id IS NULL AND version_id IS NOT NULL
  AND lowerUTF8(ecosystem) = 'pypi' AND requirements = '*' AND optional = false
  AND match(package_name, '[<>=!~]')
ORDER BY version_id
FORMAT TSV
