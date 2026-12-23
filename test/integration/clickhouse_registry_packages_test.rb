require "test_helper"

class ClickhouseRegistryPackagesTest < ActionDispatch::IntegrationTest
  setup do
    settings = {
      "CLICKHOUSE_PACKAGES_REGISTRIES" => "",
      "CLICKHOUSE_PACKAGE_NAMES_REGISTRIES" => "",
      "CLICKHOUSE_URL" => "https://clickhouse.example.org",
      "CLICKHOUSE_DATABASE" => "dependents",
      "CLICKHOUSE_USER" => "reader",
      "CLICKHOUSE_PASSWORD" => "secret"
    }
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    @a = @registry.packages.create!(name: "first", ecosystem: "cargo", downloads: 100)
    @b = @registry.packages.create!(name: "second", ecosystem: "cargo", downloads: 2)
    @path = api_v1_registry_packages_path(registry_id: @registry.name)
  end

  teardown do
    ENV.update(@previous)
  end

  def query(order, limit: 101, offset: 0, **params)
    bindings = {registry: @registry.id, limit: limit, offset: offset, **params}
    stub_request(:post, "https://clickhouse.example.org/")
      .with(query: {readonly: 1, **bindings.transform_keys { |key| "param_#{key}" } }) do |request|
        request.body.squish.include?("ORDER BY #{order} NULLS LAST, id")
      end
  end

  test "compact registry results keep ClickHouse order" do
    query("downloads ASC").to_return(body: {data: [{id: @b.id}, {id: @a.id}]}.to_json)
    get @path, params: {sort: "downloads", order: "asc", clickhouse: true, compact: true}
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal [@b.id, @a.id], response.parsed_body.pluck("id")
    refute response.parsed_body.first.key?("metadata")
  end

  test "ascending metrics allow deep pages and preserve order, filters and links" do
    query("downloads ASC", limit: 3, offset: 200, updated_after: "2026-01-01 12:00:00.123456")
      .with(body: /critical = true.*updated_at > /m)
      .to_return(body: {data: [@b, @a].map { |p| {id: p.id, updated_at: p.updated_at.utc.strftime("%F %T.%6N")} } + [{id: 42}]}.to_json)
    get @path, params: {sort: "downloads", order: "asc", clickhouse: true, page: 101, per_page: 2,
                        updated_after: "2026-01-01T12:00:00.123456Z", critical: true}
    assert_response :success
    assert_equal %w[second first], response.parsed_body.pluck("name")
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_includes response.headers["Link"], "page=102"
    assert_includes response.headers["Link"], "clickhouse=true"
  end

  test "allowlist covers HTML default and an explicit opt out keeps Postgres restrictions" do
    ENV["CLICKHOUSE_PACKAGES_REGISTRIES"] = "npmjs.org, CRATES.IO"
    query("updated_at DESC").to_return(body: {data: [{id: @b.id}]}.to_json)
    get registry_packages_path(registry_id: @registry.name)
    assert_response :success
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_includes response.body, "second"
    get @path, params: {sort: "downloads", order: "asc", clickhouse: false}
    assert_response :unprocessable_content
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "unavailable catalog preserves PostgreSQL page and direction guards" do
    ENV["CLICKHOUSE_PACKAGES_REGISTRIES"] = "*"
    query("dependent_repos_count ASC").to_return(status: 500)
    get @path, params: {sort: "dependent_repos_count", order: "asc"}
    assert_response :unprocessable_content
    query("downloads DESC", offset: 10000).to_return(status: 500)
    get @path, params: {sort: "downloads", page: 101}
    assert_response :bad_request
    assert_equal "postgresql", response.headers["X-Source"]
  end

  test "a changed timestamp cannot advance an updated_at cursor past other records" do
    query("updated_at ASC", limit: 2).to_return(body: {data: [{id: @b.id, updated_at: "2000-01-01 00:00:00.000000"}]}.to_json)
    get @path, params: {sort: "updated_at", order: "asc", clickhouse: true, per_page: 1}
    assert_response :success
    assert_equal "postgresql", response.headers["X-Source"]
    assert_equal ["first"], response.parsed_body.pluck("name")
  end

  test "missing IDs fall back to the complete PostgreSQL page" do
    query("downloads DESC").to_return(body: {data: [{id: -1}]}.to_json)
    get @path, params: {sort: "downloads", clickhouse: true}
    assert_response :success
    assert_equal %w[first second], response.parsed_body.pluck("name")
    assert_equal "postgresql", response.headers["X-Source"]
  end

  test "unsorted requests, rank and name collation stay on PostgreSQL" do
    [{}, {sort: "rank"}, {sort: "name"}].each do |options|
      get @path, params: options.merge(clickhouse: true)
      assert_response :success
      assert_equal "postgresql", response.headers["X-Source"]
    end
  end

  test "names use their own rollout and preserve validators without loading packages" do
    ENV["CLICKHOUSE_PACKAGES_REGISTRIES"] = "*"
    path = package_names_api_v1_registry_path(id: @registry.name)
    options = {sort: "downloads", per_page: 10_000}
    get path, params: options
    assert_response :success
    etag = response.headers.fetch("ETag")
    assert_nil response.headers["X-Source"]

    ENV["CLICKHOUSE_PACKAGE_NAMES_REGISTRIES"] = "CRATES.IO"
    rows = [@a, @b].map { |p| {id: p.id.to_s, name: p.name, updated_at: p.updated_at.utc.strftime("%F %T.%6N")} }
    query("downloads DESC", limit: 10_001).to_return(body: {data: rows}.to_json)
    get path, params: options
    assert_response :success
    assert_equal %w[first second], response.parsed_body
    assert_equal "clickhouse", response.headers["X-Source"]
    assert_equal etag, response.headers["ETag"]
    get path, params: options, headers: {"If-None-Match" => etag}
    assert_response :not_modified
  end

  test "names preserve prefix, postfix and funding filters on PostgreSQL" do
    path = package_names_api_v1_registry_path(id: @registry.name)
    [{prefix: "FIR"}, {postfix: "st"}, {funding: true}].each do |filter|
      get path, params: filter.merge(clickhouse: true, sort: "downloads")
      assert_response :success
      assert_equal "postgresql", response.headers["X-Source"]
      assert_equal ["first"], response.parsed_body unless filter[:funding]
    end
  end
end
