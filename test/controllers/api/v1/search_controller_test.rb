require "test_helper"

class Api::V1::SearchControllerTest < ActionDispatch::IntegrationTest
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
