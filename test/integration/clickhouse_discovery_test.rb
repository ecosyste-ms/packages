require "test_helper"

class ClickhouseDiscoveryTest < ActionDispatch::IntegrationTest
  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    settings = {"CLICKHOUSE_UNSEEN_REGISTRIES" => "global", "CLICKHOUSE_SCATTER_REGISTRIES" => "CRATES.IO",
                "CLICKHOUSE_DATABASE" => @db, "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"),
                "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => ""}
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.registry_packages (id Int64, registry_id Int32, downloads Nullable(Int64),
        critical Nullable(Bool), dependent_repos_count Nullable(Int32), dependent_packages_count Nullable(Int32),
        docker_downloads_count Nullable(Int64), docker_dependents_count Nullable(Int32),
        updated_at DateTime64(6) DEFAULT now64(6), refreshed_at DateTime DEFAULT now()) ENGINE=MergeTree ORDER BY (registry_id,id)
    SQL
    sql("CREATE TABLE #{@db}.repository_counts (id Int64, stargazers_count Nullable(Int32), forks_count Nullable(Int32), version Int64) ENGINE=ReplacingMergeTree(version) ORDER BY id")
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    other = Registry.create!(name: "docker.io", url: "https://docker.io", ecosystem: "docker")
    add_package(@registry, "high-star", 220000, 99, 0)
    add_package(@registry, "low-star", 110000, 1, 5)
    add_package(@registry, "boundary", 100000, 100, nil)
    add_package(other, "another", 140000, 30, 20)
    sql(Rails.root.join("lib/clickhouse/repository_stats.sql").read.split(";").first.gsub("dependents.", "#{@db}."))
    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")
    sql(Rails.root.join("lib/clickhouse/repository_stats_health.sql").read.gsub("dependents", @db))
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

  def add_package(registry, name, downloads, stars, forks)
    package = registry.packages.create!(name: name, ecosystem: registry.ecosystem, downloads: downloads,
      critical: true, repo_metadata: {"stargazers_count" => stars, "forks_count" => forks})
    sql("INSERT INTO #{@db}.registry_packages (id,registry_id,downloads,critical) VALUES (#{package.id},#{registry.id},#{downloads},true)")
    sql("INSERT INTO #{@db}.repository_counts VALUES (#{package.id},#{stars},#{forks || 'NULL'},toUnixTimestamp64Nano(now64(9)))")
  end

  test "registry listings keep unknown counts last until the dictionary refreshes" do
    add_package(@registry, "new", 10, 500, 12)
    path = api_v1_registry_packages_path(registry_id: @registry.name)
    get path, params: {clickhouse: true, sort: "stargazers_count"}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal %w[boundary high-star low-star new], response.parsed_body.pluck("name")

    get path, params: {clickhouse: true, sort: "forks_count", order: "asc"}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal %w[high-star low-star boundary new], response.parsed_body.pluck("name")

    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")
    get path, params: {clickhouse: true, sort: "stargazers_count", order: "asc", per_page: 2, page: 2}
    assert_response :success
    assert_equal %w[boundary new], response.parsed_body.pluck("name")
  end

  test "registry star sorting still checks updated timestamps for incremental syncs" do
    @registry.packages.find_by!(name: "low-star").update_columns(updated_at: 1.hour.ago)
    get api_v1_registry_packages_path(registry_id: @registry.name),
      params: {clickhouse: true, sort: "stargazers_count", updated_after: 30.minutes.ago.iso8601}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[boundary high-star], response.parsed_body.pluck("name")
  end

  test "unseen paginates by star count and filters registries" do
    get unseen_path, params: {per_page: 1, page: 2}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["another"], assigns(:packages).map(&:name)
    assert_equal [2, 1], assigns(:registries).map(&:last)

    get unseen_path, params: {registry: @registry.name, clickhouse: true}
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal %w[low-star high-star], assigns(:packages).map(&:name)
  end

  test "unseen breaks star ties by package ID across both sources" do
    package = @registry.packages.find_by!(name: "high-star")
    package.update!(repo_metadata: {"stargazers_count" => 1})
    sql("INSERT INTO #{@db}.repository_counts VALUES (#{package.id},1,0,toUnixTimestamp64Nano(now64(9)))")
    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")

    [true, false].each do |enabled|
      names = [1, 2].flat_map do |page|
        get unseen_path, params: {registry: @registry.name, per_page: 1, page: page, clickhouse: enabled}
        assert_response :success
        assert_equal(enabled ? "clickhouse" : "postgresql", response.headers["X-Source"])
        assigns(:packages).map(&:name)
      end
      assert_equal %w[high-star low-star], names
    end
  end

  test "scatter keeps zeroes on the chart, skips missing values and excludes docker" do
    get critical_registry_scatter_path, params: {comparison_field: "forks_count", clickhouse: true}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [[220000, 0], [110000, 5]], assigns(:points)
    assert_nil assigns(:correlation_coefficient)
    assert_equal [[@registry, 3]], assigns(:registries)

    get critical_registry_scatter_path, params: {registry: @registry.name, comparison_field: "stargazers_count"}
    assert_equal "clickhouse", response.headers["X-Source"]
    expected = assigns(:points)
    get critical_registry_scatter_path, params: {comparison_field: "stargazers_count", clickhouse: false}
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal expected, assigns(:points)
  end

  test "stale data falls back and invalid chart fields are rejected" do
    sql("ALTER TABLE #{@db}.registry_packages UPDATE refreshed_at = now() - INTERVAL 1 HOUR WHERE 1 SETTINGS mutations_sync=1")
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    get critical_registry_scatter_path, params: {comparison_field: "name", clickhouse: true}
    assert_response :bad_request
  end

  test "default scatter reads counts with an empty exclusion list and honors explicit sorts on Postgres" do
    Registry.where(ecosystem: "docker").update_all(ecosystem: "cargo")
    sql("ALTER TABLE #{@db}.registry_packages UPDATE dependent_repos_count = 42 WHERE 1 SETTINGS mutations_sync=1")
    get critical_registry_scatter_path, params: {registry: @registry.name}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [[220000, 42], [110000, 42], [100000, 42]], assigns(:points)
    get critical_registry_scatter_path, params: {registry: @registry.name, sort: "name"}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
  end

  test "unseen rejects a stale package that no longer qualifies in Postgres" do
    @registry.packages.find_by!(name: "low-star").update!(downloads: 10)
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[another high-star], assigns(:packages).map(&:name)
  end

  test "a fresh catalog with no recent upstream package changes falls back for scatter and unseen" do
    sql("ALTER TABLE #{@db}.registry_packages UPDATE updated_at = now() - INTERVAL 1 HOUR WHERE 1 SETTINGS mutations_sync=1")
    get critical_registry_scatter_path, params: {registry: @registry.name}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
  end

  test "interrupted replay only blocks reads that need repository stats" do
    sql("TRUNCATE TABLE #{@db}.repository_counts")
    sql("INSERT INTO #{@db}.repository_counts VALUES (1,1,1,toUnixTimestamp64Nano(now64(9) - INTERVAL 1 HOUR))")
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    get critical_registry_scatter_path, params: {registry: @registry.name, comparison_field: "forks_count"}
    assert_equal "postgresql", response.headers["X-Source"]
    get critical_registry_scatter_path, params: {registry: @registry.name}
    assert_equal "clickhouse", response.headers["X-Source"]
  end

  test "missing dictionary entries cannot silently remove unseen packages or chart points" do
    id = @registry.packages.find_by!(name: "low-star").id
    sql("ALTER TABLE #{@db}.repository_counts DELETE WHERE id = #{id} SETTINGS mutations_sync=1")
    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_includes assigns(:packages).map(&:id), id
    get critical_registry_scatter_path, params: {registry: @registry.name, comparison_field: "stargazers_count"}
    assert_equal "postgresql", response.headers["X-Source"]
    assert_includes assigns(:points), [110000, 1]

    sql("INSERT INTO #{@db}.repository_counts VALUES (#{id},1,NULL,toUnixTimestamp64Nano(now64(9)))")
    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")
    get unseen_path
    assert_equal "clickhouse", response.headers["X-Source"]
  end

  test "a stale dictionary falls back even when all keys exist and replay is current" do
    sql("DROP VIEW #{@db}.repository_stats_health")
    sql("CREATE VIEW #{@db}.repository_stats_health AS SELECT now() - INTERVAL 1 HOUR AS loaded_at")
    get unseen_path
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]

    get api_v1_registry_packages_path(registry_id: @registry.name), params: {clickhouse: true, sort: "forks_count"}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal %w[low-star high-star boundary], response.parsed_body.pluck("name")
  end
end
