require "test_helper"

class ClickhouseRegistryRankingsTest < ActiveSupport::TestCase
  setup do
    skip "Set CLICKHOUSE_TEST_URL for a disposable ClickHouse server" unless ENV["CLICKHOUSE_TEST_URL"]
    @db = "test_#{SecureRandom.hex(6)}"
    config = { "CLICKHOUSE_DATABASE" => @db, "CLICKHOUSE_URL" => ENV.fetch("CLICKHOUSE_TEST_URL"),
               "CLICKHOUSE_USER" => "default", "CLICKHOUSE_PASSWORD" => "" }
    @previous = config.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(config)
    WebMock.disable_net_connect!(allow_localhost: true)
    @http = Faraday.new(url: config.fetch("CLICKHOUSE_URL"))
    sql("CREATE DATABASE #{@db}")
    sql(<<~SQL)
      CREATE TABLE #{@db}.repository_counts (id UInt64, stargazers_count Nullable(Int32), forks_count Nullable(Int32),
        version UInt64) ENGINE=ReplacingMergeTree(version) ORDER BY id
    SQL
    @registry = Registry.create!(name: "example.org", ecosystem: "cargo", url: "https://example.org")
    @packages = [80, 10, 10, 0, nil, 500].each_with_index.map do |downloads, i|
      package = @registry.packages.create!(name: "test-#{i}", ecosystem: "cargo", downloads: downloads,
        dependent_repos_count: i == 3 ? 100 : 0, status: i == 5 ? "removed" : "active",
        repo_metadata: { "stargazers_count" => i }, critical: i == 5)
      sql("INSERT INTO #{@db}.repository_counts VALUES (#{package.id},#{i},NULL,toUnixTimestamp64Nano(now64(9)))")
      package
    end
    @registry.update_column(:packages_count, 4000)
    Rails.root.join("lib/clickhouse/repository_stats.sql").read.gsub("dependents.", "#{@db}.").split(";").each do |statement|
      sql(statement) if statement.present?
    end
    sql(Rails.root.join("lib/clickhouse/repository_stats_health.sql").read.gsub("dependents", @db))
    @publisher = RegistryRankingPublisher.new(@registry)
    @publisher.stubs(:check_replication!)
    @publisher.stubs(:sleep)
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

  test "a missing fork count and minus one give the same score while zero remains ranked" do
    @publisher.run(apply: true)
    before = @packages.first.reload.rankings
    sql(<<~SQL)
      INSERT INTO #{@db}.repository_counts VALUES
        (#{@packages[0].id},0,-1,toUnixTimestamp64Nano(now64(9))),
        (#{@packages[1].id},1,0,toUnixTimestamp64Nano(now64(9))),
        (#{@packages[2].id},2,1,toUnixTimestamp64Nano(now64(9)))
    SQL
    sql("SYSTEM RELOAD DICTIONARY #{@db}.repository_stats")
    assert_equal 2, @publisher.run[:changes]
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_equal before, @packages.first.reload.rankings
    assert_nil @packages.first.rankings["forks_count"]
    assert_equal 0.025, @packages[1].reload.rankings["forks_count"]
    assert_equal 0, @packages[2].reload.rankings["forks_count"]
  end

  test "other negative metrics still stop publication" do
    @packages.first.update_column(:downloads, -1)
    assert_raises(Net::HTTPFatalError) { @publisher.run(apply: true) }
    assert_equal 0, @publisher.report[:written]
  end

  test "an unreachable threshold preserves every flag while updating rankings" do
    @packages.last.update!(status: "deprecated")
    before = @packages.map(&:critical)
    preview = @publisher.run
    assert preview[:critical_threshold_unreachable]
    assert_equal [0, 0, 0], preview.values_at(:promotions, :demotions, :written)
    result = @publisher.run(apply: true)
    assert result[:critical_threshold_unreachable]
    assert_equal @packages.length, result[:written]
    assert_equal before, @packages.map { |package| package.reload.critical }
    assert_equal 0, @publisher.run[:changes]
  end

  test "matches Rails percentiles and breaks ties by ID when crossing 80 percent" do
    expected = @packages.map { |package| package.load_rankings.deep_stringify_keys }
    assert_equal @packages.size, @publisher.run(apply: true)[:written]
    assert_equal expected, @packages.map { |package| package.reload.rankings }
    assert_equal @packages.take(2), @packages.select(&:critical)
    assert_equal 0, @publisher.run[:changes]

    @registry.update_column(:ecosystem, "hackage")
    @publisher.run(apply: true)
    assert_equal [@packages[3]], @packages.select { |package| package.reload.critical }
  end
end
