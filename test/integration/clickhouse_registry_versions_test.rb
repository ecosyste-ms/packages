require "test_helper"

class ClickhouseRegistryVersionsTest < ActionDispatch::IntegrationTest
  setup do
    settings = {
      "CLICKHOUSE_VERSIONS_REGISTRIES" => "CRATES.IO",
      "CLICKHOUSE_DATABASE" => "test_#{SecureRandom.hex(6)}",
      "CLICKHOUSE_URL" => ENV["CLICKHOUSE_TEST_URL"],
      "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => ""
    }
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]

    ENV.update(settings)
    @db = settings.fetch("CLICKHOUSE_DATABASE")
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    @package = @registry.packages.create!(name: "rand", ecosystem: "cargo")
    @path = versions_api_v1_registry_path(id: @registry.name)
    @versions = [1, 2, 3].map do |n|
      @package.versions.create!(registry: @registry, number: "1.0.#{n}", metadata: {"n" => n},
        created_at: "2025-01-0#{n}", updated_at: "2025-02-01 00:00:00.00000#{n}", published_at: "2025-01-0#{n}")
    end
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.versions (registry_id Nullable(Int32), id Int64, package_id Nullable(Int32),
        created_at DateTime64(6), updated_at DateTime64(6), published_at Nullable(DateTime64(6)),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64, _peerdb_synced_at DateTime64(9) DEFAULT now64(9)) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    sql("CREATE TABLE #{@db}.packages (id Int64, _peerdb_is_deleted UInt8) ENGINE = ReplacingMergeTree ORDER BY id")
    sql("INSERT INTO #{@db}.packages VALUES (#{@package.id}, 0)")
    @versions.each { |v| mirror(v, revision: 0) }
    mirror(@versions.first, id: -1, package_id: -1)
    mirror(@versions.first, id: -2, deleted: 1)
    %w[registry_versions registry_version_changes].each do |view|
      Rails.root.join("lib/clickhouse/#{view}.sql").read.gsub(/(?:dependents|peerdb)[.]/, "#{@db}.").split(";").each do |statement|
        sql(statement) if statement.present?
      end
    end
  end

  teardown do
    sql("DROP DATABASE IF EXISTS #{@db} SYNC") if @http
    WebMock.disable_net_connect!
    ENV.update(@previous) if @previous
  end

  def sql(statement)
    result = @http.post("", statement)
    assert result.success?, result.body
  end

  def mirror(version, id: version.id, registry_id: @registry.id, package_id: @package.id, revision: 1, deleted: 0)
    sql(<<~SQL)
      INSERT INTO #{@db}.versions VALUES
        (#{registry_id}, #{id}, #{package_id}, '#{version.created_at.to_fs(:db)}',
         '#{version.updated_at.strftime("%F %T.%6N")}', '#{version.registry_published_at.to_fs(:db)}',
         #{deleted}, #{revision}, #{revision.zero? ? "now() - INTERVAL 3 DAY" : "now64(9)"})
    SQL
  end

  def refresh(view)
    sql("SYSTEM REFRESH VIEW #{@db}.#{view}")
    sql("SYSTEM WAIT VIEW #{@db}.#{view}")
  end

  test "recent rows replace old IDs before applying registry, date and page filters" do
    first, second, third = @versions
    mirror(first)
    mirror(first, revision: 2, deleted: 1)
    mirror(second, registry_id: 0)
    third.update!(published_at: "2025-01-08")
    mirror(third)
    added = @package.versions.create!(registry: @registry, number: "2.0.0", published_at: "2025-01-05")
    mirror(added)
    refresh("registry_version_changes")

    options = {published_after: "2024-12-31", published_before: "2025-01-07", per_page: 1}
    get @path, params: options
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["2.0.0"], response.parsed_body.pluck("number")
    refute_includes response.headers["Link"].to_s, 'rel="next"'

    refresh("registry_versions")
    refresh("registry_version_changes")
    get @path, params: options.except(:published_before)
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["1.0.3"], response.parsed_body.pluck("number")
    get @path, params: options.except(:published_before).merge(page: 2)
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["2.0.0"], response.parsed_body.pluck("number")
    refute_includes response.headers["Link"].to_s, 'rel="next"'
  end

  test "a late insert is included even when its sync timestamp precedes the snapshot" do
    added = @package.versions.create!(registry: @registry, number: "2.0.0", published_at: "2025-01-05")
    mirror(added)
    sql(<<~SQL)
      ALTER TABLE #{@db}.versions UPDATE _peerdb_synced_at = now() - INTERVAL 20 MINUTE
      WHERE id = #{added.id} SETTINGS mutations_sync = 1
    SQL
    refresh("registry_version_changes")
    get @path, params: {published_after: "2025-01-01"}
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal %w[2.0.0 1.0.3 1.0.2], response.parsed_body.pluck("number")
  end

  test "a page spanning a snapshot swap falls back even when both views are fresh" do
    sql("DROP VIEW #{@db}.registry_version_changes SYNC")
    sql(<<~SQL)
      CREATE VIEW #{@db}.registry_version_changes AS
      SELECT *, refreshed_at + INTERVAL 1 SECOND AS snapshot_at, 1 AS visible
      FROM #{@db}.registry_versions WHERE published_at < '2025-01-03'
    SQL
    get @path, params: {published_after: "2025-01-01"}
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[1.0.3 1.0.2], response.parsed_body.pluck("number")
  end

  test "a missed daily snapshot falls back before the change window can leave a gap" do
    sql("DROP VIEW #{@db}.registry_versions SYNC")
    sql(<<~SQL)
      CREATE VIEW #{@db}.registry_versions AS
      SELECT *, now() - INTERVAL 28 HOUR AS refreshed_at FROM #{@db}.versions FINAL
    SQL
    get @path, params: {published_after: "2025-01-01"}
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[1.0.3 1.0.2], response.parsed_body.pluck("number")
  end

  test "a successful refresh keeps quiet and empty change windows on ClickHouse" do
    ["10 MINUTE", "1 DAY"].each do |age|
      sql(<<~SQL)
        ALTER TABLE #{@db}.versions UPDATE _peerdb_synced_at = now() - INTERVAL #{age}
        WHERE _peerdb_version > 0 SETTINGS mutations_sync = 1
      SQL
      refresh("registry_version_changes")
      get @path, params: {published_after: "2025-01-01"}
      assert_equal "clickhouse", response.headers["X-Source"], age
      assert_equal %w[1.0.3 1.0.2], response.parsed_body.pluck("number")
    end
  end

  test "stale changes fall back even with a fresh snapshot" do
    sql("DROP VIEW #{@db}.registry_version_changes SYNC")
    sql(<<~SQL)
      CREATE VIEW #{@db}.registry_version_changes AS
      SELECT base.* EXCEPT refreshed_at, base.refreshed_at AS snapshot_at, now() - INTERVAL 6 MINUTE AS refreshed_at,
             1 AS visible FROM #{@db}.registry_versions AS base
    SQL
    get @path, params: {published_after: "2025-01-01"}
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[1.0.3 1.0.2], response.parsed_body.pluck("number")
  end

  test "published pages exclude orphaned and deleted versions and use PostgreSQL metadata" do
    tag = { "name" => "v1.0.3", "sha" => "first" }
    @package.update!(repo_metadata: {id: 42})
    Repository.sync_tags(@package.repo_metadata, [tag, { "name" => "1.0.3", "sha" => "second" }], Time.current)
    options = {published_after: "2025-01-01", published_before: "2025-01-10", per_page: 1}
    get @path, params: options.merge(clickhouse: false)
    expected = response.parsed_body
    get @path, params: options
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal expected, response.parsed_body
    assert_equal tag, response.parsed_body.sole.fetch("related_tag")
    assert_equal 3, response.parsed_body.sole.dig("metadata", "n")
    assert_includes response.headers["Link"], 'rel="next"'
    get @path, params: options.merge(page: 2)
    assert_equal "1.0.2", response.parsed_body.sole.fetch("number")
  end

  test "an unavailable view falls back to the requested PostgreSQL window" do
    sql("DROP VIEW #{@db}.registry_versions SYNC")
    get @path, params: {created_after: "2025-01-01", updated_before: "2025-02-01T00:00:00.000003Z"}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal ["1.0.2"], response.parsed_body.pluck("number")
  end

  test "microsecond cursor and changed versions" do
    options = {sort: "updated_at", order: "asc", updated_after: "2025-02-01T00:00:00.000001Z", created_before: "2025-01-04", clickhouse: true}
    get @path, params: options
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal %w[1.0.2 1.0.3], response.parsed_body.pluck("number")
    @versions.second.touch
    get @path, params: options
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[1.0.3 1.0.2], response.parsed_body.pluck("number")
    get @path, params: {sort: "number", created_after: "2024-01-01"}
    assert_equal "postgresql", response.headers["X-Source"]
  end
end
