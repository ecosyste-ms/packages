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
        _peerdb_is_deleted UInt8, revision UInt64) ENGINE = ReplacingMergeTree(revision) ORDER BY id
    SQL
    sql("CREATE TABLE #{@db}.packages (id Int64, _peerdb_is_deleted UInt8) ENGINE = ReplacingMergeTree ORDER BY id")
    sql("INSERT INTO #{@db}.packages VALUES (#{@package.id}, 0)")
    @versions.each do |v|
      sql("INSERT INTO #{@db}.versions VALUES (#{@registry.id}, #{v.id}, #{@package.id}, '#{v.created_at.to_fs(:db)}', '#{v.updated_at.strftime("%F %T.%6N")}', '#{v.published_at.to_fs(:db)}', 0, 1)")
    end
    sql("INSERT INTO #{@db}.versions VALUES (#{@registry.id}, -1, -1, now(), now(), '2025-01-09', 0, 1),
      (#{@registry.id}, -2, #{@package.id}, now(), now(), '2025-01-08', 0, 1),
      (#{@registry.id}, -2, #{@package.id}, now(), now(), '2025-01-08', 1, 2)")
    Rails.root.join("lib/clickhouse/registry_versions.sql").read.gsub(/(?:dependents|peerdb)[.]/, "#{@db}.").split(";").each do |statement|
      sql(statement) if statement.present?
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

  test "published pages exclude orphaned and deleted versions and use PostgreSQL metadata" do
    options = {published_after: "2025-01-01", published_before: "2025-01-10", per_page: 1}
    get @path, params: options.merge(clickhouse: false)
    expected = response.parsed_body
    get @path, params: options
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal expected, response.parsed_body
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
