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
