require "test_helper"
require_relative "../../lib/clickhouse/repository_counts"

class RepositoryCountsTest < ActiveSupport::TestCase
  test "seeds counts and resumes from completed PeerDB batches without losing unchanged metadata" do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]

    pg = ActiveRecord::Base.connection.raw_connection
    pg.exec(<<~SQL)
      CREATE TEMP TABLE packages (id bigint PRIMARY KEY, repo_metadata json) ON COMMIT DROP;
      INSERT INTO packages SELECT id, '{"stargazers_count":8,"forks_count":2}' FROM generate_series(1,5001) id;
      UPDATE packages SET repo_metadata = NULL WHERE id = 7;
      CREATE TEMP TABLE metadata_last_sync_state (job_name text, latest_batch_id_in_raw_table bigint) ON COMMIT DROP;
      INSERT INTO metadata_last_sync_state VALUES ('test', 10);
    SQL

    database = "test_#{SecureRandom.hex(6)}"
    http = Faraday.new(url: ENV.fetch("CLICKHOUSE_TEST_URL"))
    WebMock.disable_net_connect!(allow_localhost: true)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "counts.json")
      counts = Clickhouse::RepositoryCounts.new(http, pg, path, database: database, mirror: "test")
      counts.query("CREATE DATABASE #{database}")
      http.headers["X-ClickHouse-Database"] = database
      counts.query(<<~SQL)
        CREATE TABLE _peerdb_raw_test (
          _peerdb_batch_id Int64, _peerdb_destination_table_name String,
          _peerdb_timestamp Int64, _peerdb_record_type Int32, _peerdb_data String,
          _peerdb_unchanged_toast_columns String
        ) ENGINE = MergeTree ORDER BY _peerdb_batch_id
      SQL
      capture_io { counts.run(limit: 1) { pg } }
      assert_equal 5000, counts.query("SELECT count() FROM repository_counts FINAL").to_i

      events = [
        [11, "packages", 1, 1, { id: 1 }, "metadata,repo_metadata"],
        [11, "packages", 2, 1, { id: 2, repo_metadata: nil }, ""],
        [11, "packages", 3, 1, { id: 3, repo_metadata: '{"stargazers_count":0,"forks_count":0}' }, ""],
        [11, "packages", 4, 2, { id: 4 }, "_peerdb_not_backfilled_delete"],
        [11, "packages", 5, 1, { id: 5, repo_metadata: '{}' }, ""],
        [11, "packages", 6, 1, { id: 5001, repo_metadata: '{"stargazers_count":42}' }, ""],
        [11, "packages", 7, 1, { id: 5001 }, "repo_metadata"],
        [12, "versions", 8, 1, { id: 1 }, ""],
        [13, "packages", 9, 1, { id: 1, repo_metadata: '{"stargazers_count":99}' }, ""]
      ]
      data = events.map { |batch, table, ts, type, row, omitted| [batch, table, ts, type, row.to_json, omitted].to_json }
      counts.query("INSERT INTO _peerdb_raw_test FORMAT JSONCompactEachRow\n" + data.join("\n"))
      pg.exec("UPDATE metadata_last_sync_state SET latest_batch_id_in_raw_table = 12")
      previous = File.read(path)
      capture_io { counts.run { pg } }
      File.write(path, previous)
      capture_io { counts.run { pg } }
      counts.query("OPTIMIZE TABLE repository_counts FINAL")
      rows = counts.query(<<~SQL)
        SELECT id, stargazers_count, forks_count FROM repository_counts FINAL
        WHERE id <= 7 OR id = 5001 ORDER BY id FORMAT JSONCompactEachRow
      SQL
      assert_equal [[1,8,2], [2,nil,nil], [3,0,0], [4,nil,nil], [5,nil,nil], [6,8,2],
                    [7,nil,nil], [5001,42,nil]], rows.lines.map { |line| JSON.parse(line) }

      pg.exec("UPDATE metadata_last_sync_state SET latest_batch_id_in_raw_table = 14")
      assert_match(/missing PeerDB batches/, assert_raises(RuntimeError) { counts.run }.message)
      assert_equal 12, JSON.parse(File.read(path)).fetch("batch")
      assert_equal "8", counts.query("SELECT stargazers_count FROM repository_counts FINAL WHERE id = 1").strip
      counts.query("INSERT INTO _peerdb_raw_test VALUES (14, 'versions', 10, 1, '{}', '')")
      capture_io { counts.run }
      assert_equal "99", counts.query("SELECT stargazers_count FROM repository_counts FINAL WHERE id = 1").strip
    ensure
      http.headers.delete("X-ClickHouse-Database")
      counts.query("DROP DATABASE IF EXISTS #{database}")
      WebMock.disable_net_connect!
    end
  end
end
