require "test_helper"

class RegistryRankingPublisherTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "ranking.example", ecosystem: "cargo", url: "https://ranking.example")
    @one = @registry.packages.create!(name: "one", ecosystem: "cargo", status: "active", downloads: 12, critical: false,
                                    rankings: { "underproduction" => { "usage_rank" => 1 } })
    @two = @registry.packages.create!(name: "two", ecosystem: "cargo", status: "active", downloads: 0, critical: true)
    @registry.update_column(:packages_count, 4000)
    @publisher = RegistryRankingPublisher.new(@registry)
    @publisher.stubs(:check_replication!)
    @publisher.stubs(:sleep)
    ClickhouseDependents.stubs(:query).returns([{ "fresh" => 1 }])
    config = { "CLICKHOUSE_URL" => "http://ranking.test", "CLICKHOUSE_USER" => "reader",
               "CLICKHOUSE_PASSWORD" => "secret", "CLICKHOUSE_DATABASE" => "dependents" }
    @previous = config.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(config)
  end

  teardown { ENV.update(@previous) }

  def rows
    [@one, @two].each_with_index.map do |package, index|
      revision = Package.where(id: package.id).pick(Arel.sql("xmin::text")).to_i
      [package.id, revision, { downloads: index * 0.025, average: index * 0.025 }.to_json, 1 - index, 0]
    end
  end

  def respond_with(data)
    stub_request(:post, %r{http://ranking.test/}).to_return(body: data.map { |row| row.join("\t") + "\n" }.join)
  end

  test "preview and apply agree, preserve other rankings and leave a replay untouched" do
    respond_with(rows)
    report = @publisher.run
    assert_equal [2, 1, 1, 0], report.values_at(:changes, :promotions, :demotions, :written)
    refute @one.reload.critical
    assert @two.reload.critical
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert @one.reload.critical
    refute @two.reload.critical
    assert_equal 1, @one.rankings.dig("underproduction", "usage_rank")
    assert_equal 0.025, @two.rankings["average"]
    timestamp = @two.updated_at
    respond_with(rows)
    assert_equal 0, @publisher.run(apply: true)[:written]
    assert_equal timestamp, @two.reload.updated_at
  end

  test "does not reset critical flags for ineligible registries" do
    @registry.update_column(:packages_count, 2)
    respond_with(rows.each { |row| row[3] = "\\N" })
    assert_equal 2, @publisher.run(apply: true)[:written]
    refute @one.reload.critical
    assert @two.reload.critical
  end

  test "rejects incomplete, reordered or corrupt output before writing" do
    [rows.take(1), rows.reverse, rows.tap { |data| data.last[4] = 9 }].each do |bad|
      respond_with(bad)
      assert_raises(RuntimeError) { @publisher.run(apply: true) }
      refute @one.reload.critical
    end
  end

  test "recalculates the same snapshot when the dictionary catches up" do
    pending = rows.tap { |data| data.last[4] = 1 }
    stub_request(:post, %r{http://ranking.test/}).to_return(*[pending, rows].map do |data|
      { body: data.map { |row| row.join("\t") + "\n" }.join }
    end)
    ClickhouseDependents.stubs(:query).returns([{ "fresh" => 1, "ready" => 1 }])
    assert_equal [2, 2], @publisher.run(apply: true).values_at(:packages, :written)
  end

  test "refuses a snapshot with persistently missing dictionary entries" do
    respond_with(rows.tap { |data| data.first[4] = 1 })
    assert_raises(RuntimeError) { @publisher.run(apply: true) }
    refute @one.reload.critical
  end

  test "equivalent float spellings do not cause a rewrite" do
    respond_with(rows)
    @publisher.run(apply: true)
    @two.update_column(:rankings, { "average" => 25.822508972825158, "downloads" => 0.025 })
    data = rows
    data.last[2] = '{"average":25.82250897282516,"downloads":0.025}'
    respond_with(data)
    assert_equal 0, @publisher.run(apply: true)[:written]
  end

  test "skips packages changed after export" do
    data = rows
    @publisher.stubs(:check_replication!).with do
      Package.transaction(requires_new: true) { @one.update_column(:downloads, 100) }
      true
    end
    respond_with(data)
    result = @publisher.run(apply: true)
    assert_equal [1, 1], result.values_at(:written, :conflicts)
    refute @one.reload.critical
    assert_equal 100, @one.downloads
  end

  test "checks dictionary freshness and replication before applying" do
    respond_with(rows)
    ClickhouseDependents.stubs(:query).returns([{ "fresh" => 0 }])
    assert_raises(RuntimeError) { @publisher.run(apply: true) }
    ClickhouseDependents.stubs(:query).returns([{ "fresh" => 1 }])
    @publisher.stubs(:check_replication!).raises("replication behind")
    assert_raises(RuntimeError) { @publisher.run(apply: true) }
    refute @one.reload.critical
  end
end
