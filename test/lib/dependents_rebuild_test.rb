require "test_helper"
require "open3"

class DependentsRebuildTest < ActiveSupport::TestCase
  test "aliases survive missing metadata and exact spellings win over ambiguous aliases" do
    skip "Set CLICKHOUSE_BIN to run the local ClickHouse rebuild" unless ENV["CLICKHOUSE_BIN"]

    setup_sql = <<~SQL
      CREATE DATABASE snapshot;
      CREATE DATABASE candidate;
      CREATE TABLE snapshot.registries (id Int64, ecosystem String, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree ORDER BY id;
      CREATE TABLE snapshot.packages (id Int64, registry_id Int32, name Nullable(String),
        metadata Nullable(String), downloads Int64, latest_release_published_at Nullable(DateTime64(6)),
        _peerdb_version UInt64, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id;
      CREATE TABLE snapshot.versions (id Int64, package_id Int32, latest Bool, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree ORDER BY id;
      CREATE TABLE snapshot.dependencies (id Int64, version_id Int32, package_id Nullable(Int32),
        package_name String, ecosystem String, kind Nullable(String), _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree ORDER BY id;

      INSERT INTO snapshot.registries VALUES (1,'PyPI',0),(2,'SwiftPM',0);
      INSERT INTO snapshot.packages (id,registry_id,name,metadata,_peerdb_version) VALUES
        (1,1,'client',NULL,0),(2,1,'Foo_Bar','{"normalized_name":"foo-bar"}',0),
        (2,1,'Foo_Bar',NULL,9),(3,2,'consumer',NULL,0),(4,2,'github.com/Org/Repo',NULL,9),
        (5,1,'Other.A',NULL,0),(6,1,'Other_A',NULL,0),(7,2,'nonGitHub/Repo',NULL,0);
      INSERT INTO snapshot.versions VALUES (10,1,true,0),(20,3,true,0);
      INSERT INTO snapshot.dependencies VALUES
        (1,10,NULL,'FOO...Bar','pypi','runtime',0),(2,20,NULL,'github.com/org/repo','swiftpm',NULL,0),
        (3,10,NULL,'other-a','pypi','runtime',0),(4,10,NULL,'Other.A','pypi','runtime',0),
        (5,20,NULL,'nongithub/repo','swiftpm',NULL,0);
    SQL
    query = "SELECT target, source FROM ranked ORDER BY target FORMAT TabSeparated"
    sql = [setup_sql, Rails.root.join("lib/dependents/rebuild.sql").read, query].join("\n")
    output, errors, status = Dir.mktmpdir do |path|
      Open3.capture3(ENV.fetch("CLICKHOUSE_BIN"), "local", "--path=#{path}", "--multiquery",
        "--param_snapshot=snapshot", "--param_build=candidate", stdin_data: sql)
    end
    assert status.success?, errors
    assert_equal ["2\t1", "4\t3", "5\t1"], output.lines.map(&:chomp).grep(/\t/)
  end
end
