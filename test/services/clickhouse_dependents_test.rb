require "test_helper"

class ClickhouseDependentsTest < ActiveSupport::TestCase
  setup do
    config = {
      "CLICKHOUSE_URL" => "https://clickhouse.example.org",
      "CLICKHOUSE_DATABASE" => "serving",
      "CLICKHOUSE_USER" => "reader",
      "CLICKHOUSE_PASSWORD" => "secret"
    }
    @previous = config.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(config)
    @reader = ClickhouseDependents.new(42)
  end

  teardown do
    ENV.update(@previous)
  end

  def request(**params)
    stub_request(:post, "https://clickhouse.example.org/").with(
      basic_auth: ["reader", "secret"],
      headers: { "X-ClickHouse-Database" => "serving" },
      query: { readonly: 1, param_target: 42, **params }
    )
  end

  test "distinguishes zero, missing and different historical and latest counts" do
    request.to_return(
      { body: { data: [{ historical: 0, current_count: 0 }] }.to_json },
      { body: { data: [] }.to_json },
      { body: { data: [{ historical: 17, current_count: 9 }] }.to_json }
    )
    assert_equal({ historical: 0, latest: 0 }, @reader.counts)
    assert_nil @reader.counts
    assert_equal({ historical: 17, latest: 9 }, @reader.counts)
  end

  test "preserves null kinds and parses quoted counts" do
    request.with { |req| req.body.include?("current_edge = 1") }
           .to_return(body: { data: [{ kind: nil, total: "2" }, { kind: "runtime", total: "32" }] }.to_json)
    assert_equal({ nil => 2, "runtime" => 32 }, @reader.kinds)
  end

  test "filters the current kind as well as the current pair and keeps page order" do
    request(param_limit: 100, param_offset: 100, param_kind_hex: "72756e74696d65").with do |req|
      req.body.scan("current_edge = 1").size == 2 && req.body.include?("ORDER BY downloads DESC NULLS LAST, source")
    end.to_return(body: { data: [{ source: 9 }, { source: 5 }] }.to_json)
    assert_equal [9, 5], @reader.ids(kind: "runtime", sort: :downloads, page: 2)
  end

  test "historical pages include former dependents" do
    request(param_limit: 10, param_offset: 0).with { |req| !req.body.include?("current_edge") }
      .to_return(body: { data: [{ source: 3 }] }.to_json)
    assert_equal [3], @reader.ids(latest: false, per_page: 10)
  end

  test "rejects unbounded pages and unsupported options before querying" do
    assert_raises(ArgumentError) { @reader.ids(per_page: 1001) }
    assert_raises(ArgumentError) { @reader.ids(page: 0) }
    assert_raises(ArgumentError) { @reader.ids(latest: "false") }
    assert_raises(KeyError) { @reader.ids(sort: :unknown) }
  end

  test "a failed query cannot look like a missing count" do
    request.to_return(status: 500, body: "server details")
    error = assert_raises(RuntimeError) { @reader.counts }
    assert_equal "ClickHouse returned HTTP 500", error.message
  end
end
