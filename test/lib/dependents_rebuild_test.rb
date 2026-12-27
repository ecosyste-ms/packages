require "test_helper"
require "open3"
require_relative "../../lib/dependents/rebuild"

class DependentsRebuildTest < ActiveSupport::TestCase
  def setup_sql
    <<~SQL
      CREATE DATABASE snapshot;
      CREATE DATABASE candidate;
      CREATE TABLE snapshot.registries (id Int64, ecosystem String, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree ORDER BY id;
      CREATE TABLE snapshot.packages (id Int64, registry_id Int32, name Nullable(String),
        metadata Nullable(String), downloads Int64, latest_release_published_at Nullable(DateTime64(6)),
        created_at DateTime64(6), updated_at DateTime64(6), versions_count Int32,
        maintainers_count Nullable(Int32), dependent_repos_count Nullable(Int32),
        docker_downloads_count Nullable(Int64), docker_dependents_count Nullable(Int32),
        dependent_packages_count Nullable(Int32) DEFAULT 0,
        _peerdb_version UInt64, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id;
      CREATE TABLE snapshot.versions (id Int64, package_id Int32, latest Bool, _peerdb_is_deleted UInt8)
        ENGINE = ReplacingMergeTree ORDER BY id;
      CREATE TABLE snapshot.dependencies (id Int64, version_id Int32, package_id Nullable(Int32),
        package_name String, ecosystem String, kind Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64)
        ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id;

      INSERT INTO snapshot.registries VALUES (1,'PyPI',0),(2,'SwiftPM',0);
      INSERT INTO snapshot.packages (id,registry_id,name,metadata,_peerdb_version) VALUES
        (1,1,'client',NULL,0),(2,1,'Foo_Bar','{"normalized_name":"foo-bar"}',0),
        (2,1,'Foo_Bar',NULL,9),(3,2,'consumer',NULL,0),(4,2,'github.com/Org/Repo',NULL,9),
        (5,1,'Other.A',NULL,0),(6,1,'Other_A',NULL,0),(7,2,'nonGitHub/Repo',NULL,0);
      INSERT INTO snapshot.versions VALUES (10,1,true,0),(11,1,false,0),(20,3,true,0);
      INSERT INTO snapshot.dependencies VALUES
        (1,10,NULL,'FOO...Bar','pypi','runtime',0,0),(2,20,NULL,'github.com/org/repo','swiftpm',NULL,0,0),
        (3,10,NULL,'other-a','pypi','runtime',0,0),(4,10,NULL,'Other.A','pypi','runtime',0,0),
        (5,20,NULL,'nongithub/repo','swiftpm',NULL,0,0),
        (9,11,2,'Foo_Bar','pypi','runtime',0,0),(10,11,2,'Foo_Bar','pypi','dev',0,0);
    SQL
  end

  test "aliases survive missing metadata and exact spellings win over ambiguous aliases" do
    query = "SELECT target, source FROM rebuild_data WHERE section = 'ranked' ORDER BY target FORMAT TabSeparated"
    assert_equal ["2\t1", "4\t3", "5\t1"], rebuild_rows(setup_sql, query)
  end

  test "PyPI extras resolve to the distribution once per dependent package" do
    fixture = setup_sql + <<~SQL
      INSERT INTO snapshot.packages (id,registry_id,name) VALUES (8,1,'uvicorn'),(9,1,'other-client');
      INSERT INTO snapshot.versions VALUES (21,9,true,0),(22,8,true,0);
      INSERT INTO snapshot.dependencies VALUES
        (6,10,NULL,'uvicorn[standard]','pypi','runtime',0,0),
        (7,10,NULL,'Uvicorn[standard,test]','PyPI','dev',0,0),
        (8,21,NULL,'uvicorn[broken','pypi','runtime',0,0),
        (12,22,NULL,'Uvicorn[all]','pypi','runtime',0,0),
        (13,22,8,'uvicorn[test]','pypi','dev',0,0),
        (11,21,NULL,'foo.bar[http2]','pypi','runtime',0,0);
    SQL
    query = <<~SQL
      SELECT target, historical, current_count FROM rebuild_data
      WHERE section = 'counts' AND target IN (2,8) ORDER BY target;
      SELECT target, source, kind FROM rebuild_data
      WHERE section = 'edges' AND target = 8 ORDER BY kind;
    SQL
    assert_equal ["2\t2\t2", "8\t1\t1", "8\t1\tdev", "8\t1\truntime"], rebuild_rows(fixture, query)
  end

  test "extras preserve exact PyPI spellings and do not relax other lookups" do
    fixture = setup_sql + <<~SQL
      INSERT INTO snapshot.packages (id,registry_id,name) VALUES (8,2,'tool');
      INSERT INTO snapshot.dependencies VALUES
        (6,10,NULL,'Other_A[test]','pypi','exact',0,0),
        (7,10,NULL,'other-a[test]','pypi','ambiguous',0,0),
        (8,20,NULL,'tool[test]','swiftpm','other',0,0),
        (11,10,NULL,'Foo_Bar[test,]','pypi','malformed',0,0);
    SQL
    query = <<~SQL
      SELECT target, kind FROM rebuild_data WHERE section = 'edges'
      AND kind IN ('exact', 'ambiguous', 'other', 'malformed') ORDER BY target
    SQL
    assert_equal ["6\texact"], rebuild_rows(fixture, query)
  end

  test "ranked rows carry the dependent package's dates and counts" do
    fixture = setup_sql + <<~SQL
      INSERT INTO snapshot.packages
        (id, registry_id, name, created_at, updated_at, downloads, dependent_repos_count,
         maintainers_count, versions_count, docker_downloads_count, docker_dependents_count, _peerdb_version)
      VALUES (1, 1, 'client', '2025-01-02 00:00:00.123456', '2026-01-02 00:00:00.654321',
              1000, 0, NULL, 3, 4000000000, 5, 8);
    SQL
    query = <<~SQL
      SELECT source, created_at, updated_at, downloads, dependent_repos_count, maintainers_count,
             versions_count, docker_downloads_count, docker_dependents_count
      FROM rebuild_data WHERE section = 'ranked' AND target = 2 FORMAT TabSeparated
    SQL
    assert_equal ["1\t2025-01-02 00:00:00.123456\t2026-01-02 00:00:00.654321\t1000\t0\t\\N\t3\t4000000000\t5"],
      rebuild_rows(fixture, query)
  end

  test "historical links resolve in the owning registry and count each source once" do
    fixture = setup_sql + <<~SQL
      INSERT INTO snapshot.registries VALUES (3,'Alpine',0),(4,'alpine',0),(5,'Conda',0),(6,'conda',0);
      INSERT INTO snapshot.packages (id,registry_id,name) VALUES
        (8,3,'subversion-libs'),(9,3,'serf'),(10,4,'serf'),(11,5,'client'),(12,6,'redis'),
        (13,3,'other-client');
      INSERT INTO snapshot.versions VALUES (21,8,false,0),(22,8,true,0),(23,11,true,0),(24,13,false,0);
      INSERT INTO snapshot.dependencies VALUES
        (6,21,10,'serf','alpine','install',0,0),(7,22,9,'serf','alpine','install',0,0),
        (8,23,12,'redis','conda','runtime',0,0),(11,24,10,'serf','alpine','install',0,0);
    SQL
    query = <<~SQL
      SELECT target, registry_id, historical, current_count FROM rebuild_data
      WHERE section = 'counts' AND target IN (9,10,12) ORDER BY target FORMAT TabSeparated
    SQL
    assert_equal ["9\t3\t2\t1", "10\t4\t0\t0", "12\t6\t0\t0"], rebuild_rows(fixture, query)
  end

  def rebuild_rows(fixture, query)
    skip "Set CLICKHOUSE_BIN to run the local ClickHouse rebuild" unless ENV["CLICKHOUSE_BIN"]

    directory = Rails.root.join("lib/dependents")
    sql = [fixture, "USE candidate;", directory.join("prepare.sql").read, directory.join("resolve.sql").read,
           directory.join("rebuild.sql").read, query].join("\n")
    output, errors, status = Dir.mktmpdir do |path|
      Open3.capture3(ENV.fetch("CLICKHOUSE_BIN"), "local", "--path=#{path}", "--multiquery",
        "--param_snapshot=snapshot", "--param_low=1", "--param_high=13", stdin_data: sql)
    end
    assert status.success?, errors
    output.lines.map(&:chomp).grep(/\t/)
  end

  test "refreshes across ranges, publishes all three views and rolls back after a failed build" do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]

    prefix = "test_#{SecureRandom.hex(6)}"
    source = "#{prefix}_source"
    destination = "#{prefix}_serving"
    connection = Faraday.new(url: ENV.fetch("CLICKHOUSE_TEST_URL"))
    builder = Dependents::Rebuild.new(connection, source: source, range_size: 4)
    WebMock.disable_net_connect!(allow_localhost: true)
    begin
      capture_io do
        setup_sql.gsub("snapshot", source).gsub("candidate", destination).split(";").each do |statement|
          builder.query(statement) unless statement.strip.empty?
        end
        builder.query("INSERT INTO #{source}.packages (id,registry_id,name) SELECT number+100,1,toString(number) FROM numbers(20000)")
        password = SecureRandom.hex
        builder.query("CREATE USER #{prefix} IDENTIFIED BY '#{password}'")
        builder.query("GRANT ALL ON #{destination}.* TO #{prefix}")
        builder.query("GRANT SELECT ON #{source}.* TO #{prefix}")
        connection.headers["X-ClickHouse-Database"] = destination
        restricted = Faraday.new(url: ENV.fetch("CLICKHOUSE_TEST_URL")) do |http|
          http.request :authorization, :basic, prefix, password
          http.headers["X-ClickHouse-Database"] = destination
        end
        Dependents::Rebuild.new(restricted, source: source, range_size: 4).run
        assert_equal "2\n4\n5", builder.query("SELECT target FROM serving WHERE section='counts' AND historical != stored_count AND counted_at > now() - INTERVAL 1 HOUR ORDER BY target").strip
        assert_equal "1\t1", builder.query("SELECT historical, current_count FROM all_counts WHERE id=2 SETTINGS max_rows_to_read=2048").strip
        assert_equal "dev\t0\nruntime\t1", builder.query("SELECT kind, current_edge FROM edges WHERE target=2 ORDER BY kind").strip
        assert_equal "1", builder.query("SELECT count() FROM ranked WHERE target=2").strip

        # Recreate the original installation with three physical tables.
        %w[edges all_counts ranked].each do |name|
          builder.query("CREATE TABLE old_#{name} ENGINE = MergeTree ORDER BY tuple() AS SELECT * FROM #{name}")
          builder.query("DROP VIEW #{name}")
          builder.query("RENAME TABLE old_#{name} TO #{name}")
        end
        builder.query("DROP TABLE serving")
        builder.query("INSERT INTO #{source}.dependencies VALUES (1,10,NULL,'','pypi',NULL,1,1), (4,10,NULL,'','pypi',NULL,1,1)")
        builder.run
        assert_equal "1\t0", builder.query("SELECT historical, current_count FROM all_counts WHERE id=2").strip
        assert_equal "0\t0", builder.query("SELECT historical, current_count FROM all_counts WHERE id=5").strip
        assert_equal "0", builder.query("SELECT count() FROM ranked WHERE target=5").strip

        builder.query("TRUNCATE TABLE #{source}.versions")
        assert_raises(RuntimeError) { builder.run }
        assert_equal "0", builder.query("SELECT count() FROM edges WHERE target=5").strip
        builder.run(rollback: true)
        assert_equal "1", builder.query("SELECT current_count FROM all_counts WHERE id=5").strip
        assert_equal "1", builder.query("SELECT count() FROM ranked WHERE target=5").strip
        assert_equal "1", builder.query("SELECT count() FROM edges WHERE target=5").strip
        builder.run(rollback: true)
        builder.query("CREATE TABLE rebuild_lock (id Int64) ENGINE = Memory")
        assert_raises(RuntimeError) { builder.run }
        assert_equal "1", builder.query("EXISTS TABLE rebuild_lock").strip
      end
    ensure
      connection.headers.delete("X-ClickHouse-Database")
      capture_io do
        builder.query("DROP USER IF EXISTS #{prefix}")
        builder.query("DROP DATABASE IF EXISTS #{destination}")
        builder.query("DROP DATABASE IF EXISTS #{source}")
      end
      WebMock.disable_net_connect!
    end
  end
end
