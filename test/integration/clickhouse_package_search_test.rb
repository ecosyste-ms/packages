require "test_helper"

class ClickhousePackageSearchTest < ActiveSupport::TestCase
  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    settings = { "CLICKHOUSE_DATABASE" => @db, "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"),
                 "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => "" }
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.packages (
        id Int64, registry_id Nullable(Int32), name Nullable(String), ecosystem Nullable(String),
        description Nullable(String), keywords Array(String), dependent_packages_count Nullable(Int32),
        dependent_repos_count Nullable(Int32), status Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    sql(<<~SQL)
      INSERT INTO #{@db}.packages VALUES
        (1, 7, 'react', 'npm', 'react library', ['UI', 'ui'], 100, 50, 'active', 0, 1),
        (2, 7, 'react-dom', 'npm', NULL, ['UI', 'TypeScript'], 500, 100, 'active', 0, 1),
        (3, 7, '@types/react', 'npm', 'type declarations', ['typescript'], 10, 1, 'active', 0, 1),
        (4, 11, 'reactive', 'PyPI', NULL, ['ui'], NULL, NULL, 'active', 0, 1),
        (5, 12, 'redcarpet', 'rubygems', 'fast markdown parser', [], 50, 5, 'active', 0, 1),
        (6, 75, 'redcarpet', 'rubygems', 'a markdown parser', ['C++'], 2, 5, 'active', 0, 1),
        (7, 7, 'left-pad', 'npm', 'padding', ['strings'], 2, 0, 'deprecated', 0, 1),
        (8, 7, 'react-old', 'npm', NULL, ['gone'], 3, 1, 'active', 0, 1),
        (8, NULL, NULL, NULL, NULL, [], NULL, NULL, NULL, 1, 2),
        (9, 7, 'react-removed', 'npm', NULL, ['gone'], 1, 1, 'removed', 0, 1)
    SQL
    Rails.root.join("lib/clickhouse/package_search.sql").read.gsub(/(?:dependents|peerdb)[.]/, "#{@db}.").split(";").each do |statement|
      sql(statement) if statement.present?
    end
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

  test "exact names precede popular prefixes and overlapping matches count once" do
    search = ClickhousePackageSearch.new("React")
    assert_equal 1, search.results.first.fetch("id")
    assert_equal [1, 2, 3, 4], search.results.pluck("id").sort
    assert_equal [2, 1, 4], search.autocomplete.pluck("id")
    assert_equal({ total: 4, ecosystems: { "npm" => 3, "pypi" => 1 }, registries: { 7 => 3, 11 => 1 } }, search.facets)
    assert_equal({ "ui" => 3, "typescript" => 2 }, search.keyword_counts)
  end

  test "full text matches descriptions and distinguishes registries within an ecosystem" do
    search = ClickhousePackageSearch.new("markdown parser", ecosystem: "RubyGems")
    assert_equal [5, 6], search.results.pluck("id")
    assert_equal({ 12 => 1, 75 => 1 }, search.facets[:registries])
    assert_equal [6], ClickhousePackageSearch.new("markdown parser", registry_id: 75).results.pluck("id")
    assert_equal [6], ClickhousePackageSearch.new("C++").results.pluck("id")
    assert_empty ClickhousePackageSearch.new("C#").results
  end

  test "selected keywords intersect and suggestions omit selected terms" do
    search = ClickhousePackageSearch.new("react", keywords: ["TYPESCRIPT"])
    assert_equal [2, 3], search.results.pluck("id")
    assert_equal({ "ui" => 1 }, search.keyword_counts)
    both = ClickhousePackageSearch.new("", keywords: ["ui", "typescript"])
    assert_equal [2], both.results.pluck("id")
    assert_equal 1, both.facets[:total]
    assert_empty both.keyword_counts
    assert_empty ClickhousePackageSearch.new("react", keywords: ["unknown"]).results
    assert_raises(ArgumentError) { ClickhousePackageSearch.new(" ") }
  end

  test "deprecated packages appear only for exact names" do
    search = ClickhousePackageSearch.new("left-pad")
    assert_equal ["deprecated"], search.results.pluck("status")
    assert_equal 1, search.facets[:total]
    assert_equal({ "strings" => 1 }, search.keyword_counts)
    assert_empty search.autocomplete
    assert_empty ClickhousePackageSearch.new("left-pa").results
  end
end
