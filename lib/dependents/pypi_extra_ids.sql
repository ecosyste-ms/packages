SELECT id
FROM peerdb.dependencies FINAL
WHERE _peerdb_is_deleted = 0 AND package_id IS NULL
  AND lowerUTF8(ecosystem) = 'pypi' AND position(package_name, '[') > 0
ORDER BY id
FORMAT TSV
