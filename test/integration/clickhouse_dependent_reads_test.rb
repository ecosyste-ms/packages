require "test_helper"

class ClickhouseDependentReadsTest < ActionDispatch::IntegrationTest
  setup do
    settings = {
      "CLICKHOUSE_DEPENDENTS_REGISTRIES" => "",
      "CLICKHOUSE_DEPENDENT_REPOSITORY_REGISTRIES" => "",
      "CLICKHOUSE_URL" => "https://clickhouse.example.org",
      "CLICKHOUSE_DATABASE" => "dependents",
      "CLICKHOUSE_USER" => "reader",
      "CLICKHOUSE_PASSWORD" => "secret"
    }
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    @target = registry.packages.create!(name: "rand", ecosystem: "cargo", dependent_packages_count: 5000)
    @a = registry.packages.create!(name: "first", ecosystem: "cargo")
    @b = registry.packages.create!(name: "second", ecosystem: "cargo")
    @params = {registry_id: registry.name, id: @target.name}
  end

  teardown do
    ENV.update(@previous)
  end

  def query(fragment, **params)
    stub_request(:post, "https://clickhouse.example.org/")
      .with(query: { readonly: 1, param_target: @target.id, **params.transform_keys { |key| "param_#{key}" } }) { |req| req.body.squish.include?(fragment) }
  end

  def counts
    query("FROM all_counts").to_return(body: {data: [{ historical: 5000, current_count: 201 }]}.to_json)
  end

  test "compact dependents load declarations for the displayed releases in one query" do
    counts
    query("ORDER BY source", limit: 2, offset: 0).to_return(body: {data: [{source: @b.id}, {source: @a.id}]}.to_json)
    attrs = {package_id: @target.id, package_name: "rand", ecosystem: "cargo", kind: "runtime"}
    @a.update!(latest_release_number: "2.0.0")
    @b.update!(latest_release_number: "1.0.0")
    @a.versions.create!(number: "1.0.0").dependencies.create!(**attrs, requirements: "old")
    v = @a.versions.create!(number: "2.0.0", latest: true)
    dep = v.dependencies.create!(**attrs, requirements: "^0.8", optional: true)
    v.dependencies.create!(**attrs, requirements: "0.9", kind: "development")
    v.dependencies.create!(**attrs, package_id: @b.id, package_name: "second", requirements: "*")
    @b.versions.create!(number: "1.0.0", latest: true).dependencies.create!(**attrs, package_id: nil, requirements: ">= 0.7")

    path = dependent_packages_api_v1_registry_package_path(**@params, clickhouse: true, per_page: 2, compact: true)
    get path
    original = response.parsed_body
    refute original.first.key?("dependency_requirements")
    assert_queries_match(/FROM "dependencies"/, count: 1) do
      get path, params: {include_requirements: true}, headers: {"If-None-Match" => response.headers["ETag"]}
    end
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal original, response.parsed_body.map { |p| p.except("dependency_requirements") }
    compact = YAML.load_file(Rails.root.join("openapi/api/v1/openapi.yaml")).dig("components", "schemas", "CompactPackage")
    assert_empty response.parsed_body.first.keys - compact.fetch("properties").keys
    assert_equal [[">= 0.7"], ["^0.8", "0.9"]], response.parsed_body.map { |p| p.fetch("dependency_requirements").pluck("requirements") }
    assert_equal true, response.parsed_body.last["dependency_requirements"].first["optional"]

    etag = response.headers["ETag"]
    dep.update!(requirements: "^0.9")
    get path, params: {include_requirements: true}, headers: {"If-None-Match" => etag}
    assert_response :success
    assert_equal "^0.9", response.parsed_body.last["dependency_requirements"].first["requirements"]
  end

  test "full dependent listings filter declarations by kind and keep historical rows" do
    attrs = {package_id: @target.id, package_name: "rand", ecosystem: "cargo", kind: "runtime"}
    @a.update!(latest_release_number: "2.0.0")
    @b.update!(latest_release_number: "2.0.0")
    v = @a.versions.create!(number: "2.0.0", latest: true)
    v.dependencies.create!(**attrs, requirements: "0.8")
    v.dependencies.create!(**attrs, kind: "development", requirements: "0.9")
    @b.versions.create!(number: "1.0.0").dependencies.create!(**attrs, requirements: "0.7")
    @b.versions.create!(number: "2.0.0", latest: true)
    get dependent_packages_api_v1_registry_package_path(**@params, latest: false, kind: "runtime", include_requirements: true)
    assert_response :success
    rows = response.parsed_body.index_by { |p| p["name"] }
    assert_equal [{"requirements" => "0.8", "kind" => "runtime", "optional" => false}], rows.fetch("first").fetch("dependency_requirements")
    assert_empty rows.fetch("second").fetch("dependency_requirements")
  end

  test "historical dependents in another registry require an explicit link to the target" do
    mirror = Registry.create!(name: "mirror.example", url: "https://mirror.example", ecosystem: "cargo")
    local = mirror.packages.create!(name: @target.name, ecosystem: "cargo")
    source = mirror.packages.create!(name: "client", ecosystem: "cargo", latest_release_number: "2.0")
    attrs = {package_name: @target.name, ecosystem: "cargo", kind: "runtime"}
    source.versions.create!(number: "1.0", latest: false).dependencies.create!(**attrs, package_id: @target.id, requirements: "0.7")
    release = source.versions.create!(number: "2.0", latest: true)
    release.dependencies.create!(**attrs, package_id: local.id, requirements: "0.8")
    release.dependencies.create!(**attrs, requirements: "0.9")
    path = dependent_packages_api_v1_registry_package_path(**@params, latest: false, include_requirements: true, compact: true)

    get path
    assert_response :success
    assert_empty response.parsed_body.first.fetch("dependency_requirements")

    release.dependencies.create!(**attrs, package_id: @target.id, requirements: "1.0")
    get path
    assert_response :success
    assert_equal ["1.0"], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
  end

  test "cached dependents match PyPI extras without borrowing other packages' requirements" do
    registry = Registry.create!(name: "pypi.org", url: "https://pypi.org", ecosystem: "PyPI")
    target = registry.packages.create!(name: "some-lib", ecosystem: "pypi")
    source = registry.packages.create!(name: "client", ecosystem: "pypi", latest_release_number: "1.0")
    release = source.versions.create!(number: "1.0", latest: true)
    attrs = {package_name: "Some_Lib[http]", ecosystem: "pypi", kind: "runtime"}
    release.dependencies.create!(**attrs, requirements: "<2")
    release.dependencies.create!(**attrs, ecosystem: "npm", requirements: "^1")
    release.dependencies.create!(**attrs, package_name: "some-lib-other", requirements: "*")
    release.dependencies.create!(**attrs, package_id: source.id, requirements: "==1")
    TopDependentPackage.create!(package: target, sort: "downloads", dependent_ids: [source.id])

    get dependent_packages_api_v1_registry_package_path(registry_id: registry.name, id: target.name,
      sort: "downloads", compact: true, include_requirements: true)
    assert_equal "top_dependent_packages", response.headers["X-Source"]
    assert_equal ["<2"], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
  end

  test "PyPI and SwiftPM prefer exact names and ignore ambiguous aliases" do
    [
      ["pypi", "Other.A", "Other_A", "Other_A[test]", "other-a[test]"],
      ["swiftpm", "github.com/org/Tool", "github.com/org/TOOL", "github.com/org/TOOL", "github.com/org/tool"]
    ].each do |ecosystem, name, other, exact, ambiguous|
      registry = Registry.create!(name: "#{ecosystem}.org", url: "https://#{ecosystem}.org", ecosystem: ecosystem)
      target = registry.packages.create!(name: name, ecosystem: ecosystem)
      source = registry.packages.create!(name: "client", ecosystem: ecosystem, latest_release_number: "1.0")
      release = source.versions.create!(number: "1.0", latest: true)
      release.dependencies.create!(package_name: name, package_id: target.id, ecosystem: ecosystem, requirements: "==1")
      release.dependencies.create!(package_name: exact, ecosystem: ecosystem, requirements: "==2")
      release.dependencies.create!(package_name: ambiguous, ecosystem: ecosystem, requirements: "==3")
      path = dependent_packages_api_v1_registry_package_path(registry_id: registry.name, id: name, include_requirements: true)

      get path
      assert_response :success
      assert_equal %w[==1 ==2 ==3], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
      registry.packages.create!(name: other, ecosystem: ecosystem)
      get path
      assert_response :success
      assert_equal ["==1"], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
    end
  end

  test "full ClickHouse pages resolve cross-registry CocoaPods subspecs and handle a missing latest release" do
    registry = Registry.create!(name: "cocoapods.org", url: "https://cocoapods.org", ecosystem: "cocoapods")
    @target = registry.packages.create!(name: "Pod", ecosystem: "cocoapods")
    source = registry.packages.create!(name: "client", ecosystem: "cocoapods", latest_release_number: "1.0")
    blank = registry.packages.create!(name: "blank", ecosystem: "cocoapods")
    release = source.versions.create!(number: "1.0", latest: true)
    attrs = {package_name: "Pod/Core", package_id: @a.id, ecosystem: "cocoapods"}
    dep = release.dependencies.create!(**attrs, requirements: "~> 1")
    counts
    query("ORDER BY source", limit: 2, offset: 0).to_return(body: {data: [{source: source.id}, {source: blank.id}]}.to_json)
    path = dependent_packages_api_v1_registry_package_path(registry_id: registry.name, id: @target.name,
      clickhouse: true, per_page: 2, include_requirements: true)
    previous = ENV["SHARED_PACKAGE_TAGS"]
    ENV["SHARED_PACKAGE_TAGS"] = "true"
    get path
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal ["~> 1"], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
    assert_empty response.parsed_body.last.fetch("dependency_requirements")
    etag = response.headers.fetch("ETag")
    dep.update!(requirements: "~> 2")
    get path, headers: {"If-None-Match" => etag}
    assert_response :success
    assert_equal ["~> 2"], response.parsed_body.first.fetch("dependency_requirements").pluck("requirements")
  ensure
    ENV["SHARED_PACKAGE_TAGS"] = previous
  end

  test "repository reads require opt-in and fall back when the dictionary is unavailable" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    args = @params.merge(sort: "stargazers_count")
    get dependent_packages_api_v1_registry_package_path(**args)
    assert_equal "postgresql", response.headers["X-Source"]

    ENV["CLICKHOUSE_DEPENDENT_REPOSITORY_REGISTRIES"] = "CRATES.IO"
    counts
    failure = query("dictGetOrNull", limit: 100, offset: 0).to_return(status: 403)
    get dependent_packages_api_v1_registry_package_path(**args)
    assert_requested failure
    assert_equal "postgresql", response.headers["X-Source"]
    get dependent_packages_api_v1_registry_package_path(**args, order: "asc", clickhouse: false)
    assert_response :unprocessable_content
  end

  test "star thresholds filter totals, kinds and pages while zero and missing counts sort separately" do
    with_repository_stats do |path|
      get path, params: {clickhouse: true, sort: "stargazers_count", latest: false}
      assert_equal "clickhouse", response.headers["X-Source"]
      assert_equal %w[second first missing], response.parsed_body.pluck("name")
      get path, params: {clickhouse: true, min_stars: 0, latest: false, sort: "forks_count", per_page: 1}
      assert_equal "2", response.headers["total-count"]
      assert_equal ["first"], response.parsed_body.pluck("name")
      assert_includes response.headers["link"], "min_stars=0"
      get path, params: {clickhouse: true, min_stars: 42, kind: "runtime"}
      assert_equal "0", response.headers["total-count"]
      assert_empty response.parsed_body
      get dependent_packages_registry_package_path(**@params, clickhouse: true, min_stars: 42,
        kind: "runtime", latest: false, sort: "stargazers_count")
      assert_equal "clickhouse", response.headers["X-Source"]
      assert_select "a[href*='min_stars=42']", text: /runtime\s+1/
    end
  end

  test "download and date filters apply to totals and kind membership" do
    with_repository_stats do |path|
      get path, params: {clickhouse: true, min_downloads: 20, sort: "downloads", order: "asc"}
      assert_equal "2", response.headers["total-count"]
      assert_equal %w[second first], response.parsed_body.pluck("name")
      get path, params: {clickhouse: true, min_downloads: 20, min_stars: 1, kind: "runtime", latest: false}
      assert_equal "1", response.headers["total-count"]
      assert_equal ["second"], response.parsed_body.pluck("name")
      get path, params: {clickhouse: true, sort: "created_at", order: "asc",
        created_after: "2026-01-01T00:00:00.123456Z", updated_after: "2026-01-02T00:00:00+00:00"}
      assert_equal "1", response.headers["total-count"]
      assert_equal ["second"], response.parsed_body.pluck("name")
      get path, params: {clickhouse: true, updated_after: "2026-01-03T00:00:00Z"}
      assert_equal "0", response.headers["total-count"]
      assert_empty response.parsed_body
    end
  end

  test "ascending sorts use package IDs for ties and put missing values last" do
    with_repository_stats do |path|
      %w[dependent_repos_count dependent_packages_count maintainers_count versions_count
         docker_downloads_count docker_dependents_count updated_at latest_release_published_at
         stargazers_count forks_count].each do |sort|
        get path, params: {clickhouse: true, sort: sort, order: "asc", latest: false}
        assert_equal "clickhouse", response.headers["X-Source"], sort
        expected = sort == "forks_count" ? %w[second first missing] : %w[first second missing]
        assert_equal expected, response.parsed_body.pluck("name"), sort
      end
    end
  end

  def with_repository_stats
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]

    database = "test_#{SecureRandom.hex(6)}"
    ENV.update("CLICKHOUSE_DATABASE" => database, "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"),
               "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => "")
    WebMock.disable_net_connect!(allow_localhost: true)
    http = Faraday.new(url: ENV.fetch("CLICKHOUSE_TEST_URL"))
    begin
      load_repository_stats(http, database)
      yield dependent_packages_api_v1_registry_package_path(**@params)
    ensure
      http.post("", "DROP DATABASE IF EXISTS #{database}")
      WebMock.disable_net_connect!
    end
  end

  def load_repository_stats(http, database)
    missing = @target.registry.packages.create!(name: "missing", ecosystem: "cargo")
    sql = <<~SQL
      CREATE DATABASE #{database};
      CREATE TABLE #{database}.repository_counts (
        id Int64, stargazers_count Nullable(Int32), forks_count Nullable(Int32), version Int64
      ) ENGINE = ReplacingMergeTree(version) ORDER BY id;
      INSERT INTO #{database}.repository_counts VALUES
        (#{@a.id}, 0, 4, 0), (#{@b.id}, 1, 8, 0), (#{@b.id}, 42, 0, 10);
      CREATE VIEW #{database}.all_counts AS SELECT #{@target.id} AS id, 3 AS historical, 2 AS current_count;
      CREATE TABLE #{database}.edges (target Int64, source Int64, current_edge UInt8, kind String) ENGINE = Memory;
      INSERT INTO #{database}.edges VALUES
        (#{@target.id}, #{@a.id}, 1, 'runtime'), (#{@target.id}, #{@b.id}, 0, 'runtime'),
        (#{@target.id}, #{@b.id}, 1, 'test'), (#{@target.id}, #{missing.id}, 0, 'runtime');
      CREATE VIEW #{database}.serving AS
        SELECT 'ranked' AS section, target, source, max(current_edge) AS current_edge,
               if(source = #{@a.id}, 40, if(source = #{@b.id}, 20, NULL)) AS downloads,
               if(source = #{missing.id}, NULL, source) AS dependent_repos_count,
               source AS versions_count, source AS maintainers_count, source AS by_count,
               source AS docker_downloads_count, source AS docker_dependents_count,
               toDateTime64('2026-01-01 00:00:00.123456', 6, 'UTC') + toIntervalMicrosecond(source - #{@a.id}) AS created_at,
               toDateTime64('2026-01-03 00:00:00', 6, 'UTC') AS updated_at, created_at AS released
        FROM #{database}.edges GROUP BY target, source;
    SQL
    sql << Rails.root.join("lib/clickhouse/repository_stats.sql").read.gsub("dependents.", "#{database}.")
    sql.split(";").each do |statement|
      next if statement.strip.empty?
      result = http.post("", statement)
      assert result.success?, result.body
    end
  end

  test "compact dependents keep ClickHouse order and pagination" do
    counts
    query("ORDER BY downloads DESC NULLS LAST", limit: 2, offset: 0)
      .to_return(body: {data: [{source: @b.id}, {source: @a.id}]}.to_json)
    get dependent_packages_api_v1_registry_package_path(**@params, sort: "downloads", clickhouse: true, compact: true, per_page: 2)
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [@b.id, @a.id], response.parsed_body.pluck("id")
    refute response.parsed_body.first.key?("metadata")
    assert_includes response.headers["Link"], "compact=true"

    path = dependent_packages_api_v1_registry_package_path(**@params, sort: "downloads", clickhouse: true, per_page: 2)
    get path, headers: {"If-None-Match" => response.headers["ETag"]}
    assert_response :success
    assert_nil response.headers["Last-Modified"]
    get path, headers: {"If-None-Match" => response.headers.fetch("ETag")}
    assert_response :not_modified
  end

  test "URL override bypasses the top 100, preserves order and keeps the override on the next page" do
    @target.top_dependent_packages.create!(sort: "downloads", dependent_ids: [@a.id], updated_at: Time.current)
    counts
    query("ORDER BY downloads DESC NULLS LAST", limit: 2, offset: 100)
      .to_return(body: {data: [{source: @b.id}, {source: @a.id}]}.to_json)

    get dependent_packages_api_v1_registry_package_path(**@params, sort: "downloads", clickhouse: true, page: 51, per_page: 2)
    assert_response :success
    assert_equal %w[second first], response.parsed_body.pluck("name")
    assert_equal "201", response.headers["total-count"]
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_includes response.headers["link"], "clickhouse=true"
    assert_includes response.headers["link"], "page=52"
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "registry allowlist matches names case insensitively and false forces the original query" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "npmjs.org, CRATES.IO"
    counts
    query("FROM edges WHERE target = {target:UInt64} GROUP BY kind")
      .to_return(body: {data: [{kind: "runtime", total: 18}]}.to_json)
    get dependent_package_kinds_api_v1_registry_package_path(**@params, latest: false)
    assert_equal({"runtime" => 18}, response.parsed_body)
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_includes response.headers["Cache-Control"], "public"

    get dependent_package_kinds_api_v1_registry_package_path(**@params, latest: false, clickhouse: false)
    assert_equal({}, response.parsed_body)
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "popular HTML pages include kinds and preserve the URL override in filters" do
    counts
    query("current_edge = 1 GROUP BY kind").to_return(body: {data: [{kind: "runtime", total: 153}]}.to_json)
    query("released DESC NULLS FIRST", limit: 100, offset: 0, kind_hex: "runtime".unpack1("H*"))
      .to_return(body: {data: [{source: @a.id}]}.to_json)
    get dependent_packages_registry_package_path(**@params, clickhouse: true, kind: "runtime")
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_select "input[name=clickhouse][value=true]"
    assert_select "a[href*='clickhouse=true']", text: /runtime\s+153/
  end

  test "dependent sorting survives kind and history links without carrying the page" do
    counts
    query("current_edge = 1 GROUP BY kind").to_return(body: {data: [{kind: "runtime", total: 153}]}.to_json)
    query("downloads ASC", limit: 100, offset: 100).to_return(body: {data: [{source: @a.id}]}.to_json)
    get dependent_packages_registry_package_path(**@params, clickhouse: true, sort: "downloads", order: "asc", page: 2)
    assert_response :success
    assert_select "select[name=sort] option[selected][value=downloads]"
    assert_select "select[name=order] option[selected][value=asc]"
    %w[kind=runtime latest=false].each do |filter|
      assert_select "a[href*='#{filter}'][href*='sort=downloads'][href*='order=asc'][href*='clickhouse=true']:not([href*='page='])"
    end
  end

  test "unsupported dates and forced PostgreSQL retain PostgreSQL semantics" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    get dependent_packages_api_v1_registry_package_path(**@params, created_after: "January 1, 2025", clickhouse: true)
    assert_equal [], response.parsed_body
    assert_equal "postgresql", response.headers["X-Source"]
    get dependent_packages_api_v1_registry_package_path(**@params, sort: "downloads", order: "asc", clickhouse: false)
    assert_response :unprocessable_content
  end

  test "deep historical pages are available only when ClickHouse serves them" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    counts
    query("ORDER BY source", limit: 10, offset: 1000)
      .to_return({ body: {data: [{source: @b.id}]}.to_json }, {status: 503})
    args = @params.merge(page: 101, per_page: 10, latest: false)
    get dependent_packages_api_v1_registry_package_path(**args)
    assert_equal ["second"], response.parsed_body.pluck("name")
    assert_equal "5000", response.headers["total-count"]
    assert_equal "clickhouse", response.headers["X-Source"]

    get dependent_packages_api_v1_registry_package_path(**args)
    assert_response :bad_request
    assert_equal "postgresql", response.headers["X-Source"]
    get dependent_packages_api_v1_registry_package_path(**args, sort: "name")
    assert_response :bad_request
    get dependent_packages_api_v1_registry_package_path(**args, clickhouse: false)
    assert_response :bad_request
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "a page beyond the available dependents stays empty without a deep query" do
    counts
    get dependent_packages_api_v1_registry_package_path(**@params, page: 999999, clickhouse: true)
    assert_response :success
    assert_equal [], response.parsed_body
    assert_equal "201", response.headers["total-count"]
  end

  test "dependent totals stay separate by release scope and download filter" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    counts
    current = query("current_edge = 1 GROUP BY kind").to_return(body: {data: [{kind: "runtime", total: 12}]}.to_json)
    query("FROM edges WHERE target = {target:UInt64} GROUP BY kind")
      .to_return(body: {data: [{kind: "runtime", total: 18}]}.to_json)
    kinds = dependent_package_kinds_api_v1_registry_package_path(**@params)
    2.times do
      get kinds
      assert_equal({"runtime" => 12}, response.parsed_body)
    end
    assert_requested current, times: 1
    get kinds, params: {latest: false}
    assert_equal({"runtime" => 18}, response.parsed_body)

    path = dependent_packages_api_v1_registry_package_path(**@params, page: 99999)
    {100 => 21, 500 => 0}.each do |downloads, total|
      filtered = query("count() AS total FROM serving", min_downloads: downloads)
        .to_return(body: {data: [{total: total}]}.to_json)
      2.times do
        get path, params: {min_downloads: downloads}
        assert_equal total.to_s, response.headers["total-count"]
      end
      assert_requested filtered, times: 1
    end
  end

  test "pages share totals for a day while reading the requested IDs each time" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    totals = query("FROM all_counts").to_return(
      {body: {data: [{historical: 5000, current_count: 201}]}.to_json},
      {body: {data: [{historical: 5001, current_count: 202}]}.to_json}
    )
    query("ORDER BY source", limit: 1, offset: 0).to_return(body: {data: [{source: @a.id}]}.to_json)
    query("ORDER BY source", limit: 1, offset: 1).to_return(body: {data: [{source: @b.id}]}.to_json)
    path = dependent_packages_api_v1_registry_package_path(**@params, per_page: 1)
    get path
    assert_equal ["first"], response.parsed_body.pluck("name")
    assert_equal "201", response.headers["total-count"]
    get path, params: {page: 2, latest: false}
    assert_equal ["second"], response.parsed_body.pluck("name")
    assert_equal "5000", response.headers["total-count"]
    assert_requested totals, times: 1

    travel 24.hours + 1.minute do
      get path
      assert_equal "202", response.headers["total-count"]
    end
  end

  test "unavailable or missing counts fall back to a real PostgreSQL relationship" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    version = @a.versions.create!(number: "1.0.0", latest: true)
    version.dependencies.create!(package_id: @target.id, package_name: "rand", ecosystem: "cargo", requirements: "*", kind: "runtime")
    totals = query("FROM all_counts").to_return({status: 503}, {body: {data: []}.to_json})
    2.times do
      get dependent_packages_api_v1_registry_package_path(**@params)
      assert_equal ["first"], response.parsed_body.pluck("name")
      assert_equal "postgresql", response.headers["X-Source"]
    end
    get dependent_packages_api_v1_registry_package_path(**@params)
    assert_requested totals, times: 3
  end
end
