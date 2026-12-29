require "test_helper"

class ClickhouseKeywordsTest < ActionDispatch::IntegrationTest
  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    settings = {"CLICKHOUSE_KEYWORDS_REGISTRIES" => "CRATES.IO", "CLICKHOUSE_DATABASE" => @db,
      "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"), "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => ""}
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    other = Registry.create!(name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.packages (registry_id Nullable(Int32), id Int64, keywords Array(String), status String,
        created_at DateTime64(6) DEFAULT now(), updated_at DateTime64(6) DEFAULT now(), downloads Int64,
        dependent_repos_count Int32, dependent_packages_count Int32, latest_release_published_at Nullable(DateTime64(6)),
        versions_count Int32, maintainers_count Int32, docker_downloads_count Int64, docker_dependents_count Int32,
        _peerdb_is_deleted UInt8) ENGINE = ReplacingMergeTree ORDER BY id
    SQL
    @a = add_package(@registry, "first", "json", 1)
    add_package(@registry, "second", "yaml", 2, "removed")
    add_package(other, "elsewhere", "json", 3)
    add_package(other, "deleted", "deleted", 4, "active", 1).delete
    Rails.root.join("lib/clickhouse/keyword_packages.sql").read.gsub(/(?:dependents|peerdb)[.]/, "#{@db}.").split(";").each do |statement|
      sql(statement) if statement.present?
    end
  end

  teardown do
    sql("DROP DATABASE IF EXISTS #{@db} SYNC") if @http
    WebMock.disable_net_connect!
    ENV.update(@previous) if @previous
  end

  def add_package(registry, name, word, downloads, status = "active", deleted = 0)
    package = registry.packages.create!(name: name, ecosystem: registry.ecosystem, keywords: ["cli", word], status: status, downloads: downloads)
    sql("INSERT INTO #{@db}.packages (registry_id,id,keywords,status,downloads,_peerdb_is_deleted) VALUES (#{registry.id}, #{package.id}, ['cli','#{word}'], '#{status}', #{downloads}, #{deleted})")
    package
  end

  def sql(statement)
    result = @http.post("", statement)
    assert result.success?, result.body
  end

  test "keyword counts cover active packages and keep integer counts" do
    get api_v1_keywords_path, params: {clickhouse: true}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [["cli", 2], ["json", 2]], response.parsed_body.pluck("name", "packages_count")
    get keywords_registry_path(@registry.name)
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_includes response.body, "json"
    assert_select "a", text: "yaml", count: 0
  end

  test "global API pages include inactive packages and tally related keywords across the full sample" do
    get api_v1_keyword_path(id: "cli"), params: {clickhouse: true, page: 2, per_page: 1}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal ["second"], response.parsed_body.fetch("packages").pluck("name")
    assert_equal [["json", 2], ["yaml", 1]], response.parsed_body.fetch("related_keywords").pluck("name", "packages_count")

    get api_v1_keyword_path(id: "cli"), params: {clickhouse: true, page: 2, per_page: 1, compact: true}
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["second"], response.parsed_body.fetch("packages").pluck("name")
    assert response.parsed_body.fetch("packages").first.key?("package_url")

    @a.update_column(:keywords, [])
    get api_v1_keyword_path(id: "cli"), params: {clickhouse: true}
    assert_equal "postgresql", response.headers["X-Source"]
    refute_includes response.parsed_body.fetch("packages").pluck("name"), "first"
  end

  test "global HTML keeps PostgreSQL ranking and active-only related keywords" do
    get keyword_path("cli"), params: {clickhouse: true}
    assert_response :success
    assert_equal "mixed", response.headers["X-Source"]
    assert_select "a[href='/keywords/json']"
    assert_select "a[href='/keywords/yaml']", count: 0
    get api_v1_keyword_path(id: "cli")
    assert_nil response.headers["X-Source"]
  end

  test "registry pages keep their sort and exclude other registries" do
    get keyword_registry_path(@registry.name, "cli"), params: {sort: "downloads", per_page: 1}
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_includes response.body, "second"
    refute_includes response.body, "elsewhere"
    get keyword_registry_path(@registry.name, "cli"), params: {sort: "name"}
    assert_equal "postgresql", response.headers["X-Source"]
  end
end
