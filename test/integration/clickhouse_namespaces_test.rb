require "test_helper"

class ClickhouseNamespacesTest < ActionDispatch::IntegrationTest
  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    settings = {"CLICKHOUSE_NAMESPACES_REGISTRIES" => "CRATES.IO", "CLICKHOUSE_DATABASE" => @db,
                "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"), "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => ""}
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    @path = api_v1_registry_namespaces_path(registry_id: @registry.name)
    sql("CREATE DATABASE #{@db}")
    sql("CREATE TABLE #{@db}.registry_packages (updated_at DateTime64(6)) ENGINE=Memory")
    sql("INSERT INTO #{@db}.registry_packages VALUES (now64(6))")
    sql(<<~SQL)
      CREATE TABLE #{@db}.packages (id Int64, registry_id Nullable(Int32), namespace Nullable(String),
        _peerdb_is_deleted UInt8, _peerdb_version UInt64) ENGINE=ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    %w[z z a B].each_with_index do |namespace, i|
      @registry.packages.create!(name: "test-#{i}", namespace: namespace, ecosystem: "cargo")
      sql("INSERT INTO #{@db}.packages VALUES (#{i},#{@registry.id},'#{namespace}',0,1)")
    end
    sql(<<~SQL)
      INSERT INTO #{@db}.packages VALUES (4,#{@registry.id},NULL,0,1),(5,#{@registry.id},'deleted',0,1),
        (5,#{@registry.id},'deleted',1,2),(6,#{@registry.id+1},'a',0,1)
    SQL
    Rails.root.join("lib/clickhouse/registry_namespaces.sql").read.gsub(/(?:dependents|peerdb)[.]/, "#{@db}.").split(";").each do |statement|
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

  test "API preserves counts, URLs and pagination while paging tied namespaces consistently" do
    get @path, params: {per_page: 1, clickhouse: false}
    assert_response :success
    first = response.parsed_body
    get @path, params: {per_page: 1}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal first, response.parsed_body
    assert_equal "3", response.headers["total-count"]
    assert_equal "3", response.headers["total-pages"]
    assert_includes response.headers["link"], 'rel="next"'

    [true, false].each do |enabled|
      entries = [1, 2].flat_map do |page|
        get @path, params: {per_page: 2, page: page, clickhouse: enabled}
        assert_response :success
        assert_equal(enabled ? "clickhouse" : "postgresql", response.headers["X-Source"])
        response.parsed_body.pluck("name", "packages_count")
      end
      assert_equal [["z", 2], ["B", 1], ["a", 1]], entries
    end
    get @path, params: {per_page: 2, page: 3}
    assert_equal [], response.parsed_body
    assert_equal "3", response.headers["total-count"]
  end

  test "HTML pages use the same order and the API falls back if the view is unavailable" do
    get registry_namespaces_path(@registry.name), params: {page: 2, per_page: 1, clickhouse: true}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal [["B", 1]], assigns(:namespaces)

    sql("DROP VIEW #{@db}.registry_namespaces SYNC")
    get @path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal 3, response.parsed_body.size
  end

  test "a newly refreshed namespace view does not hide a stalled package mirror" do
    sql("TRUNCATE TABLE #{@db}.registry_packages")
    sql("INSERT INTO #{@db}.registry_packages VALUES (now64(6) - INTERVAL 1 HOUR)")
    get @path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal "3", response.headers["total-count"]
    get registry_namespaces_path(@registry.name)
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
  end
end
