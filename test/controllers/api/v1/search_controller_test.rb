require "test_helper"

class Api::V1::SearchControllerTest < ActionDispatch::IntegrationTest
  test "concurrency rejections give retry guidance and timeouts remain unavailable" do
    settings = { "CLICKHOUSE_URL" => "http://clickhouse.test", "CLICKHOUSE_SEARCH_USER" => "search",
                 "CLICKHOUSE_SEARCH_PASSWORD" => "", "CLICKHOUSE_SEARCH_DATABASE" => "packages_search" }
    previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    stub_request(:post, %r{http://clickhouse.test/}).to_return(
      { status: 500, headers: { "X-ClickHouse-Exception-Code" => "202" } },
      { status: 500, body: "Code: 202. DB::Exception: Too many simultaneous queries" },
      { status: 500, headers: { "X-ClickHouse-Exception-Code" => "159" } },
      { status: 200, body: '{"data":[]}' }
    )
    [api_v1_search_path(q: "http"), search_path(q: "http")].each do |path|
      get path
      assert_response :too_many_requests
      assert_equal "2", response.headers["Retry-After"]
      assert_includes response.headers["Cache-Control"], "no-store"
    end
    get api_v1_search_path(q: "http")
    assert_response :service_unavailable
    assert_nil response.headers["Retry-After"]
    get api_v1_search_path(q: "http")
    assert_response :success
    assert_equal 0, response.parsed_body["total"]
  ensure
    ENV.update(previous)
  end

  test "empty results use only the facet query and expire after a minute" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ClickhousePackageSearch.expects(:query).twice.returns([])
    2.times do
      get api_v1_search_path(q: "missing")
      assert_response :success
      assert_equal [], response.parsed_body["results"]
    end
    travel 61.seconds do
      get api_v1_search_path(q: "missing")
      assert_response :success
    end
  end

  test "invalid requests never reach ClickHouse" do
    ClickhousePackageSearch.expects(:new).never
    [{}, {q: " "}, {q: "http", sort: "id"}, {keywords: %w[a b c d e f]},
     {license: "MIT", page: 101}, {q: "test", per_page: 0}, {q: "test", page: [1]}, {keywords: {a: "b"}}].each do |filters|
      get api_v1_search_path, params: filters
      assert_response :bad_request
      assert response.parsed_body["error"].present?
    end
    get api_v1_search_path(registry: "missing.invalid")
    assert_response :not_found
    assert_equal "Registry not found", response.parsed_body["error"]
  end

  test "search outages return an uncached JSON error" do
    ClickhousePackageSearch.stubs(:query).raises(ClickhouseReader::Unavailable)
    get api_v1_search_path(q: "http")
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    assert response.parsed_body["error"].present?
  end
end
