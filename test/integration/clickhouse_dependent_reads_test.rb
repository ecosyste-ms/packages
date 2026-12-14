require "test_helper"

class ClickhouseDependentReadsTest < ActionDispatch::IntegrationTest
  setup do
    settings = {
      "CLICKHOUSE_DEPENDENTS_REGISTRIES" => "",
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

  test "unsupported filters and directions retain PostgreSQL semantics" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    get dependent_packages_api_v1_registry_package_path(**@params, min_downloads: 20, clickhouse: true)
    assert_equal [], response.parsed_body
    assert_equal "postgresql", response.headers["X-Source"]
    get dependent_packages_api_v1_registry_package_path(**@params, sort: "downloads", order: "asc")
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

  test "unavailable or missing counts fall back to a real PostgreSQL relationship" do
    ENV["CLICKHOUSE_DEPENDENTS_REGISTRIES"] = "*"
    version = @a.versions.create!(number: "1.0.0", latest: true)
    version.dependencies.create!(package_id: @target.id, package_name: "rand", ecosystem: "cargo", requirements: "*", kind: "runtime")
    query("FROM all_counts").to_return({status: 503}, {body: {data: []}.to_json})
    2.times do
      get dependent_packages_api_v1_registry_package_path(**@params)
      assert_equal ["first"], response.parsed_body.pluck("name")
      assert_equal "postgresql", response.headers["X-Source"]
    end
  end
end
