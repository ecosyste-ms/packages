require "test_helper"

class SearchControllerTest < ActionDispatch::IntegrationTest
  test "blank form and non HTML requests do not query ClickHouse" do
    ClickhousePackageSearch.expects(:new).never
    get search_path(q: " ")
    assert_response :success
    assert_select "form[action='/search'] input[name=q]"
    get search_path(q: "react", format: :json)
    assert_response :not_acceptable
    get search_path(q: "react"), as: :json
    assert_response :not_acceptable
  end

  test "clearing the search preserves sort and page size without a lookup" do
    ClickhousePackageSearch.expects(:new).never
    get search_path(q: "", sort: "downloads", per_page: 1)
    assert_response :success
    assert_select "form input[type=hidden][name=sort][value=downloads]", count: 1
    assert_select "form input[type=hidden][name=per_page][value='1']", count: 1
    assert_select "article", count: 0
  end

  test "missing search credentials never fall back to the shared reader" do
    settings = { "CLICKHOUSE_URL" => "http://clickhouse.test", "CLICKHOUSE_USER" => "shared",
                 "CLICKHOUSE_PASSWORD" => "shared", "CLICKHOUSE_DATABASE" => "dependents",
                 "CLICKHOUSE_SEARCH_USER" => "search", "CLICKHOUSE_SEARCH_DATABASE" => "packages_search",
                 "CLICKHOUSE_SEARCH_PASSWORD" => nil }
    previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    Faraday.expects(:new).never
    get search_path(q: "swift")
    assert_response :service_unavailable
  ensure
    ENV.update(previous)
  end

  test "invalid sort and filter choices are rejected before querying ClickHouse" do
    ClickhousePackageSearch.expects(:new).never
    [{ sort: "downloads DESC" }, { released_within: "week" }, { critical: "sometimes" }].each do |options|
      get search_path(q: "http", **options)
      assert_response :bad_request
    end
  end

  test "outage keeps the query and returns an uncached error" do
    ClickhousePackageSearch.stubs(:query).raises(ClickhouseReader::Unavailable)
    get search_path(q: "http client")
    assert_response :service_unavailable
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_select "input[value='http client']"
  end

  test "no results and excessive filters" do
    ClickhousePackageSearch.stubs(:query).returns([])
    get search_path(q: "missing")
    assert_select "p", /No packages matched/
    get search_path(keywords: %w[a b c d e f])
    assert_response :bad_request
    get search_path(q: "react", page: 0)
    assert_response :bad_request
  end
end
