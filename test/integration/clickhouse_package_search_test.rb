require "test_helper"

class ClickhousePackageSearchTest < ActionDispatch::IntegrationTest
  test "API search returns paginated summaries and counts for all matches" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    registry = Registry.create!(id: 7, name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    Package.create!(id: 14, registry: registry, name: "codec-plus", ecosystem: "npm", description: "Audio codec", latest_release_number: "1.2")
    filters = { q: "codec", sort: "stargazers_count", license: "mit", per_page: 1 }
    get api_v1_search_path(**filters)
    assert_response :success
    assert_equal "2", response.headers["Total-Count"]
    assert_includes response.headers["Link"], 'rel="next"'
    data = response.parsed_body
    assert_equal 2, data["total"]
    assert_equal 1, data["results"].size
    result = data["results"].first
    assert_equal 14, result["id"]
    assert_equal "Audio codec", result["description"]
    assert_equal "1.2", result["latest_release_number"]
    assert_equal api_v1_registry_package_url(registry_id: "npmjs.org", id: "codec-plus"), result["package_url"]
    refute result.key?("repo_metadata")
    facets = data["facets"]
    assert_equal({"npmjs.org" => 2}, facets["registries"])
    assert_equal({"npm" => 2}, facets["ecosystems"])
    assert_equal 2, facets["licenses"]["MIT"]
    assert_equal 1, facets["critical"]
    assert_equal 2, facets["keywords"]["audio"]
    assert_equal 1, facets["released_within"]["month"]
    search_requests = /[?&]param_term=/
    get api_v1_search_path(**filters)
    assert_equal data, response.parsed_body
    assert_requested :post, search_requests, times: 3
    get api_v1_search_path(**filters, page: 2)
    assert_equal [13], response.parsed_body["results"].pluck("id")
    assert_requested :post, search_requests, times: 4
    get api_v1_search_path(**filters, page: 3)
    assert_response :not_found
    get api_v1_search_path(critical: true, registry: "npmjs.org", keywords: ["audio"], released_within: "month")
    assert_equal [13], response.parsed_body["results"].pluck("id")
    get api_v1_search_path(q: "thisdoesnotmatch")
    assert_response :success
    assert_equal [], response.parsed_body["results"]
    assert_equal 0, response.parsed_body["total"]
  end

  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    settings = { "CLICKHOUSE_SEARCH_DATABASE" => @db, "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"),
                 "CLICKHOUSE_SEARCH_USER" => "default", "CLICKHOUSE_SEARCH_PASSWORD" => "" }
    @previous = settings.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(settings)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: settings.fetch("CLICKHOUSE_URL"))
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.packages (
        id Int64, registry_id Nullable(Int32), name Nullable(String), ecosystem Nullable(String),
        description Nullable(String), keywords Array(String), dependent_packages_count Nullable(Int32),
        dependent_repos_count Nullable(Int32), status Nullable(String), _peerdb_is_deleted UInt8, _peerdb_version UInt64, rankings Nullable(String),
        normalized_licenses Array(String), critical Nullable(Bool),
        latest_release_published_at Nullable(DateTime64(6)), first_release_published_at Nullable(DateTime64(6)),
        downloads Nullable(Int64), downloads_period Nullable(String)
      ) ENGINE = ReplacingMergeTree(_peerdb_version) ORDER BY id
    SQL
    sql(<<~SQL)
      INSERT INTO #{@db}.packages (id, registry_id, name, ecosystem, description, keywords, dependent_packages_count,
        dependent_repos_count, status, _peerdb_is_deleted, _peerdb_version, rankings) VALUES
        (1, 7, 'react', 'npm', 'react library', ['UI', 'ui'], 100, 50, 'active', 0, 1, NULL),
        (2, 7, 'react-dom', 'npm', NULL, ['UI', 'TypeScript'], 500, 100, 'active', 0, 1, NULL),
        (3, 7, '@types/react', 'npm', 'type declarations', ['typescript'], 10, 1, 'active', 0, 1, NULL),
        (4, 11, 'reactive', 'PyPI', NULL, ['ui'], NULL, NULL, 'active', 0, 1, NULL),
        (5, 12, 'redcarpet', 'rubygems', 'fast markdown parser', [], 50, 5, 'active', 0, 1, NULL),
        (6, 75, 'redcarpet', 'rubygems', 'a markdown parser', ['C++'], 2, 5, 'active', 0, 1, NULL),
        (7, 7, 'left-pad', 'npm', 'padding', ['strings'], 2, 0, 'deprecated', 0, 1, NULL),
        (8, 7, 'react-old', 'npm', NULL, ['gone'], 3, 1, 'active', 0, 1, NULL),
        (8, NULL, NULL, NULL, NULL, [], NULL, NULL, NULL, 1, 2, NULL),
        (9, 7, 'react-removed', 'npm', NULL, ['gone'], 1, 1, 'removed', 0, 1, NULL),
        (10, 7, 'wordpress', 'npm', 'WordPress client', [], 11, 99, 'active', 0, 1, '{"average":2.37}'),
        (11, 9, 'johnpbloch/wordpress', 'packagist', 'WordPress', [], 425, 2193, 'active', 0, 1, '{"average":0.34}'),
        (12, 9, 'composer/installers', 'packagist', 'installer', ['wordpress'], 6093, 45936, 'active', 0, 1, '{"average":0.09}')
    SQL
    sql(<<~SQL)
      INSERT INTO #{@db}.packages VALUES
        (13, 7, 'codec', 'npm', NULL, ['audio'], 20, 90, 'active', 0, 1, '{"average":2}',
         ['MIT','MIT','Apache-2.0'], true, now() - INTERVAL 2 DAY, now() - INTERVAL 5 YEAR, 99, 'last-month'),
        (14, 7, 'codec-plus', 'npm', NULL, ['audio'], 50, 80, 'active', 0, 1, '{"average":1}',
         ['MIT'], false, now() - INTERVAL 6 MONTH, now() - INTERVAL 2 YEAR, 120, 'total'),
        (15, 7, 'codecs', 'npm', NULL, [], NULL, NULL, 'active', 0, 1, NULL,
         [], NULL, NULL, NULL, NULL, NULL)
    SQL
    sql("CREATE TABLE #{@db}.repository_counts (id Int64, stargazers_count Nullable(Int32), forks_count Nullable(Int32), version Int64) ENGINE=ReplacingMergeTree(version) ORDER BY id")
    sql("INSERT INTO #{@db}.repository_counts VALUES (10, 50, 0, 1), (11, 50, 0, 1), (12, 100, 0, 1)")
    sql("INSERT INTO #{@db}.repository_counts SELECT 13, 10, 2, toUnixTimestamp64Nano(now64(9)) UNION ALL SELECT 14, 100, 4, 1")
    sql(Rails.root.join("lib/clickhouse/repository_stats.sql").read.split(";").first.gsub("dependents.", "#{@db}."))
    sql(Rails.root.join("lib/clickhouse/repository_stats_health.sql").read.gsub("dependents", @db))
    @build = Rails.root.join("lib/clickhouse/package_search.sql").read.gsub(/(?:packages_search|peerdb|dependents)[.]/, "#{@db}.").split(";").compact_blank
    @build.each do |statement|
      sql(statement)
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

  test "the build stops before table creation when the star feed or dictionary is stale" do
    sql("DROP VIEW #{@db}.repository_stats_health")
    sql("CREATE VIEW #{@db}.repository_stats_health AS SELECT now() - INTERVAL 1 HOUR AS loaded_at")
    assert_build_rejected("stale repository dictionary")

    sql("DROP VIEW #{@db}.repository_stats_health")
    sql(Rails.root.join("lib/clickhouse/repository_stats_health.sql").read.gsub("dependents", @db))
    sql("TRUNCATE TABLE #{@db}.repository_counts")
    assert_build_rejected("stale repository counts")
    sql("INSERT INTO #{@db}.repository_counts VALUES (13, 10, 2, 1)")
    assert_build_rejected("stale repository counts")
  end

  test "a snapshot with no star counts fails the final check" do
    sql("TRUNCATE TABLE #{@db}.search_ranked")
    sql("INSERT INTO #{@db}.search_ranked (id, name) VALUES (1, 'react')")
    response = @http.post("", @build.last)
    assert_includes response.body, "missing search star counts"
  end

  def assert_build_rejected(message)
    @build.each do |statement|
      response = @http.post("", statement)
      next if response.success?

      assert_includes response.body, message
      return
    end
    flunk "Rebuild accepted #{message}"
  end

  test "exact names precede popular prefixes and overlapping matches count once" do
    search = ClickhousePackageSearch.new("React")
    assert_equal 1, search.results.first.fetch("id")
    assert_equal [1, 2, 3, 4], search.results.pluck("id").sort
    assert_equal [2, 1, 4], search.autocomplete.pluck("id")
    assert_equal({ total: 4, ecosystems: { "npm" => 3, "pypi" => 1 }, registries: { 7 => 3, 11 => 1 } }, search.facets.slice(:total, :ecosystems, :registries))
    assert_equal({ "ui" => 3, "typescript" => 2 }, search.keyword_counts)
  end

  test "page two combines remaining full text matches with prefix matches" do
    get api_v1_search_path(q: "react", sort: "name", per_page: 2, page: 2)
    assert_response :success
    data = response.parsed_body
    assert_equal ["react-dom", "reactive"], data["results"].pluck("name")
    assert_equal 4, data["total"]
    assert_equal 3, data["facets"]["keywords"]["ui"]
  end

  test "star sorting breaks ties by relevance across pages" do
    get api_v1_search_path(q: "wordpress", sort: "stargazers_count", per_page: 2)
    assert_response :success
    assert_equal [12, 11], response.parsed_body["results"].pluck("id")
    get api_v1_search_path(q: "wordpress", sort: "stargazers_count", per_page: 2, page: 2)
    assert_equal [10], response.parsed_body["results"].pluck("id")
  end

  test "a well ranked namespaced package can beat an exact name and a popular keyword match" do
    assert_equal [11, 12, 10], ClickhousePackageSearch.new("wordpress").results.pluck("id")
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

  test "HTML search preserves the ranking and combines facet links" do
    Registry.create!(id: 7, name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    get search_path(q: "react", ecosystem: "npm")
    assert_response :success
    assert_select "article h3 a", count: 3 do |links|
      assert_equal "react", links.first.text
    end
    assert_select "aside a", /npmjs.org/ do |links|
      get links.first["href"]
    end
    assert_select "aside a", /typescript/ do |links|
      get links.first["href"]
    end
    assert_select "input[name=registry][value='npmjs.org']"
    assert_select "input[name=ecosystem][value=npm]"
    assert_select "article", count: 2
    assert_select "a[aria-label='Remove keyword typescript']" do |links|
      get links.first["href"]
    end
    assert_select "article", count: 3
  end

  test "facets count packages once and all filters apply to text and prefix matches" do
    facets = ClickhousePackageSearch.new("codec").facets
    assert_equal 3, facets[:total]
    assert_equal({ "MIT" => 2, "Apache-2.0" => 1 }, facets[:licenses])
    assert_equal 1, facets[:critical]
    assert_equal({ "month" => 1, "year" => 2, "3years" => 2 }, facets[:released_within])
    search = ClickhousePackageSearch.new("codec", license: "mit", critical: true, released_within: "month")
    assert_equal [13], search.results.pluck("id")
    assert_equal 1, search.facets[:total]
    assert_equal({ "audio" => 1 }, search.keyword_counts)
    assert_equal [13], search.autocomplete.pluck("id")
  end

  test "sorting uses the indexed values and puts missing values last" do
    %w[rank dependent_packages_count first_release_published_at downloads stargazers_count].each do |sort|
      assert_equal [14, 13, 15], ClickhousePackageSearch.new("codec", sort: sort).results.pluck("id"), sort
    end
    %w[name dependent_repos_count latest_release_published_at].each do |sort|
      assert_equal [13, 14, 15], ClickhousePackageSearch.new("codec", sort: sort).results.pluck("id"), sort
    end
  end

  test "sort links and paginated results retain the selected filters" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Registry.create!(id: 7, name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    get search_path(q: "codec", per_page: 1)
    assert_select "aside a[aria-current=true]", "Relevance"
    get css_select("aside a[href*='sort=stargazers_count']").first["href"]
    assert_response :success
    assert_select "article", /100 stars/
    assert_select "article h3 a", "codec-plus"
    assert_select "aside a[aria-current=true]", "Most stars"
    get css_select("aside a[href*='license=MIT']").first["href"]
    assert_select "form input[name=license][value=MIT]", count: 1
    next_page = css_select(".pagination .next a").first["href"]
    2.times do
      get next_page
      assert_select "article h3 a", "codec"
      assert_select "article", /10 stars/
    end
    assert_requested :post, /[?&]param_term=/, times: 8
    get css_select("aside a[href*='critical=true']").first["href"]
    assert_response :success
    assert_select "article h3 a", "codec"
    assert_select ".pagination", count: 0
    get search_path(q: "codec", license: "MIT", released_within: "year", sort: "downloads")
    assert_select "article", /120 downloads total/
    assert_select "article", count: 2
    get search_path(critical: true, sort: "rank")
    assert_select "article", /Top 2%/
    get search_path(q: "codec", sort: "first_release_published_at")
    assert_select "article", /First release/
    get search_path(q: "codec", sort: "dependent_repos_count")
    assert_select "article", /90 dependent repositories/
  end

  test "pagination covers tied matches beyond the candidate limits and preserves filters" do
    Registry.create!(id: 7, name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    sql(<<~SQL)
      INSERT INTO #{@db}.packages (id, registry_id, name, ecosystem, description, keywords, dependent_packages_count, dependent_repos_count, status, _peerdb_is_deleted, _peerdb_version, rankings)
      SELECT number + 100, 7, concat('widget-', toString(number)), 'npm', 'widget', ['ui'], 1, 1, 'active', 0, 1, NULL
      FROM numbers(123)
    SQL
    sql("INSERT INTO #{@db}.search_names (id,registry_id,ecosystem,name,key,status,cost,keywords,doc) SELECT id, 7, ecosystem, name, name, status, 1, keywords, name FROM #{@db}.packages WHERE id >= 100")
    sql("INSERT INTO #{@db}.search_ranked (id,registry_id,ecosystem,name,key,cost,codes,doc) SELECT id, registry_id, ecosystem, name, key, cost, [joinGet('#{@db}.search_codes','code','ui')], doc FROM #{@db}.search_names WHERE id >= 100")

    filters = { q: "widget", ecosystem: "npm", registry: "npmjs.org", keywords: ["ui"] }
    get search_path(**filters)
    assert_select "article", count: Pagy::DEFAULT[:limit]
    get search_path(q: "widget", per_page: 5000)
    assert_select "input[name=per_page][value='#{Pagy::DEFAULT[:limit_max]}']"
    assert_select "aside a[href*='per_page=#{Pagy::DEFAULT[:limit_max]}']"

    get api_v1_search_path(**filters, per_page: 1, page: 100)
    assert_response :success
    assert_equal "123", response.headers["Total-Count"]
    assert_equal "100", response.headers["Total-Pages"]
    refute_includes response.headers["Link"], 'rel="next"'
    assert_equal ["widget-99"], response.parsed_body["results"].pluck("name")

    filters[:per_page] = 20
    get search_path(**filters)
    assert_select ".pagination .prev a[href]", count: 0
    names = []
    7.times do |i|
      assert_response :success
      names.concat(css_select("article h3 a").map(&:text))
      break if i == 6

      link = css_select(".pagination .next a[href]").first["href"]
      expected = search_path(**filters, page: i + 2)
      assert_equal Rack::Utils.parse_nested_query(URI(expected).query), Rack::Utils.parse_nested_query(URI(link).query)
      get link
    end
    assert_equal 123.times.map { |i| "widget-#{i}" }, names
    assert_select ".pagination .next a[href]", count: 0
    assert_select ".pagination [aria-current=page]", text: "7"
    assert_select "section p", /121–123 of\s+123 packages/
    get css_select(".pagination .prev a[href]").first["href"]
    assert_select "article h3 a", text: "widget-100"
    get search_path(**filters, page: 8)
    assert_response :not_found
  end
end
