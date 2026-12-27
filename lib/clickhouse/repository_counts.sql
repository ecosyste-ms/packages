INSERT INTO repository_counts (id, stargazers_count, forks_count, version)
WITH JSONExtractString(_peerdb_data, 'repo_metadata') AS metadata
SELECT JSONExtractInt(_peerdb_data, 'id'),
       if(_peerdb_record_type = 2, NULL, JSONExtract(metadata, 'stargazers_count', 'Nullable(Int32)')),
       if(_peerdb_record_type = 2, NULL, JSONExtract(metadata, 'forks_count', 'Nullable(Int32)')),
       _peerdb_timestamp
FROM {db:Identifier}.{raw:Identifier}
WHERE _peerdb_batch_id > {low:Int64} AND _peerdb_batch_id <= {high:Int64}
  AND _peerdb_destination_table_name = 'packages'
  AND (_peerdb_record_type = 2 OR NOT has(splitByChar(',', _peerdb_unchanged_toast_columns), 'repo_metadata'))
