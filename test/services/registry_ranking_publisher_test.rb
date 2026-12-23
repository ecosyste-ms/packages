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
      [package.id, revision, { downloads: index * 0.025, average: index * 0.025 }.to_json, 1 - index, 0, 0]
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

  test "preview works in a read-only PostgreSQL transaction without a lease" do
    respond_with(rows)
    Package.transaction(requires_new: true) do
      Package.connection.execute("SET TRANSACTION READ ONLY")
      assert_equal "on", Package.connection.select_value("SHOW transaction_read_only")
      assert_equal [2, 0], @publisher.run.values_at(:changes, :written)
      raise ActiveRecord::Rollback
    end
  end

  test "renews the lock while waiting for dictionary entries before any writes" do
    respond_with(rows.tap { |data| data.first[5] = 1 })
    @publisher.expects(:sleep).once.with do
      Package.connection.execute("UPDATE registry_ranking_leases SET expires_at = now() + interval '10 seconds' WHERE registry_id = #{@registry.id}")
      true
    end
    ClickhouseDependents.expects(:query).with do |sql, *|
      next false unless sql.include?("arrayAll")
      assert_in_delta 900, Package.connection.select_value("SELECT extract(epoch FROM expires_at - clock_timestamp()) FROM registry_ranking_leases WHERE registry_id = #{@registry.id}"), 2
      true
    end.raises("stop polling")
    assert_equal "stop polling", assert_raises(RuntimeError) { @publisher.run(apply: true) }.message
    assert_equal 0, @publisher.report[:written]
  end

  test "a failed release preserves the result or original error" do
    Package.connection.stubs(:exec_delete).raises(ActiveRecord::ConnectionNotEstablished)
    respond_with(rows)
    assert_equal 2, @publisher.run(apply: true)[:written]
    expire_lease
    respond_with([])
    assert_equal "incomplete ranking results", assert_raises(RuntimeError) { @publisher.run(apply: true) }.message
  end

  test "does not reset critical flags for ineligible registries" do
    @registry.update_column(:packages_count, 2)
    respond_with(rows.each { |row| row[3] = "\\N" })
    assert_equal 2, @publisher.run(apply: true)[:written]
    refute @one.reload.critical
    assert @two.reload.critical
  end

  test "rejects incomplete, reordered or corrupt output before writing" do
    [rows.take(1), rows.reverse, rows.tap { |data| data.last.delete_at(3) }, rows.tap { |data| data.last[5] = 9 }].each do |bad|
      respond_with(bad)
      assert_raises(RuntimeError) { @publisher.run(apply: true) }
      refute @one.reload.critical
    end
  end

  test "recalculates the same snapshot when the dictionary catches up" do
    pending = rows.tap { |data| data.last[5] = 1 }
    stub_request(:post, %r{http://ranking.test/}).to_return(*[pending, rows].map do |data|
      { body: data.map { |row| row.join("\t") + "\n" }.join }
    end)
    ClickhouseDependents.stubs(:query).returns([{ "fresh" => 1, "ready" => 1 }])
    assert_equal [2, 2], @publisher.run(apply: true).values_at(:packages, :written)
  end

  test "polls the next missing IDs after the first hundred arrive" do
    @registry.packages.insert_all!(99.times.map { |i| { name: "extra-#{i}", ecosystem: "cargo" } })
    complete = @registry.packages.order(:id).pluck(:id, Arel.sql("xmin::text")).map do |id, revision|
      [id, revision, '{"average":10}', 0, 0, 0]
    end
    stub_request(:post, %r{http://ranking.test/}).to_return(*[0, 100, 101].map do |ready|
      { body: complete.each_with_index.map { |row, i| (row.take(5) << (i < ready ? 0 : 1)).join("\t") + "\n" }.join }
    end)
    ClickhouseDependents.expects(:query).with(regexp_matches(/arrayAll/), ids: complete.first(100).map(&:first).to_json)
      .returns([{ "ready" => 1 }])
    ClickhouseDependents.expects(:query).with(regexp_matches(/arrayAll/), ids: [complete.last.first].to_json)
      .returns([{ "ready" => 1 }])
    assert_equal 101, @publisher.run[:packages]
  end

  test "rechecks replication and retries the same batch after a lock timeout" do
    respond_with(rows)
    @publisher.expects(:check_replication!).twice
    @publisher.expects(:write_batch).raises(ActiveRecord::LockWaitTimeout).then.returns(
      { "matched" => 2, "changed" => 2, "affected" => 2, "promotions" => 1, "demotions" => 1 }
    ).twice
    assert_equal [1, 2], @publisher.run(apply: true).values_at(:retries, :written)
  end

  test "reports committed progress when replication stays unhealthy" do
    respond_with(rows)
    @publisher.stubs(:check_replication!).returns(true).then.raises(ReplicationCheck::UnhealthySlot)
    stub_const(RegistryRankingPublisher, :BATCH_SIZE, 1) do
      assert_raises(ReplicationCheck::UnhealthySlot) { @publisher.run(apply: true) }
    end
    assert_equal [@one.id, 1, 2], @publisher.report.values_at(:through_id, :written, :retries)
    assert @one.reload.critical
    assert @two.reload.critical
  end

  test "refuses a snapshot with persistently missing dictionary entries" do
    respond_with(rows.tap { |data| data.first[5] = 1 })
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

  test "small changes accumulate against the last stored scores" do
    @one.update_columns(critical: true, rankings: { "average" => 0.01, "downloads" => 90 })
    @two.update_columns(critical: false, rankings: { "average" => 90.5, "downloads" => 0.01 })
    data = rows
    data.first[2] = { average: 0.010004, downloads: 90.024 }.to_json
    data.last[2] = { average: 90.476, downloads: 0.009996 }.to_json
    respond_with(data)
    assert_equal 0, @publisher.run(apply: true)[:written]

    data.first[2] = { average: 0.010011, downloads: 90.024 }.to_json
    data.last[2] = { average: 90.449, downloads: 0.009996 }.to_json
    respond_with(data)
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_equal 0.010011, @one.reload.rankings["average"]
    assert_equal 90.449, @two.reload.rankings["average"]
  end

  test "registry growth spreads writes across packages with equal scores" do
    @registry.packages.insert_all!(1_000.times.map do |i|
      { name: "equal-#{i}", ecosystem: "cargo", status: "active", critical: false,
        rankings: { "average" => 20.5 } }
    end)
    snapshot = lambda do
      @registry.packages.order(:id).pluck(:id, Arel.sql("xmin::text")).map do |id, revision|
        [id, revision, { average: 20.485 }.to_json, 0, 0, 0]
      end
    end
    respond_with(snapshot.call)
    changes = @publisher.run[:changes]
    assert_includes 350..600, changes
    assert_equal changes, @publisher.run(apply: true)[:written]
    respond_with(snapshot.call)
    assert_equal 0, @publisher.run[:changes]
  end

  test "integer average cutoffs and metric badge changes bypass the tolerance" do
    @one.update_columns(critical: true, rankings: { "average" => 19.999 })
    @two.update_columns(critical: false, rankings: { "downloads" => 0.14999 })
    data = rows
    data.first[2] = { average: 20.0 }.to_json
    data.last[2] = { downloads: 0.15001 }.to_json
    respond_with(data)
    assert_equal 2, @publisher.run(apply: true)[:written]
    refute @registry.packages.top(20).exists?(@one.id)
    assert_equal 0.15001, @two.reload.rankings["downloads"]
  end

  test "missing and zero scores remain distinct from tiny percentiles" do
    @one.update_columns(critical: true, rankings: nil)
    @two.update_columns(critical: false, rankings: { "downloads" => nil })
    data = rows
    data.first[2] = { downloads: nil }.to_json
    data.last[2] = { downloads: 0 }.to_json
    respond_with(data)
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_equal({ "downloads" => nil }, @one.reload.rankings)
    assert_equal 0, @two.reload.rankings["downloads"]

    data = rows
    data.first[2] = { downloads: nil, forks_count: 0.00001 }.to_json
    data.last[2] = { downloads: 0.00001 }.to_json
    respond_with(data)
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_equal 0.00001, @one.reload.rankings["forks_count"]
    assert_equal 0.00001, @two.reload.rankings["downloads"]

    data = rows
    data.first[2] = { downloads: nil, forks_count: nil }.to_json
    data.last[2] = { downloads: 0.00001 }.to_json
    respond_with(data)
    assert_equal 1, @publisher.run(apply: true)[:written]
    assert_nil @one.reload.rankings.fetch("forks_count")
  end

  test "a percentile just below a decimal midpoint updates only the badge that changes in Ruby" do
    @one.update_columns(critical: true, rankings: { "average" => 1.8499 })
    @two.update_columns(critical: false, rankings: { "average" => 1.8501 })
    score = 37.fdiv(2_000) * 100
    data = rows
    data.each { |row| row[2] = { average: score }.to_json }
    respond_with(data)

    assert_equal 1, @publisher.run[:changes]
    assert_equal 1, @publisher.run(apply: true)[:written]
    assert_equal 1.9, @one.reload.rankings["average"].round(1)
    assert_equal 1.8501, @two.reload.rankings["average"]
  end

  test "top one percent and visible badge changes bypass the tolerance" do
    @one.update_columns(critical: true, rankings: { "average" => 0.9999 })
    @two.update_columns(critical: false, rankings: { "average" => 10.05 })
    data = rows
    data.first[2] = { average: 1.0 }.to_json
    data.last[2] = { average: 10.049 }.to_json
    respond_with(data)
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_equal 1.0, @one.reload.rankings["average"]
    assert_equal 10.049, @two.reload.rankings["average"]
  end

  def lease_token
    Package.connection.select_value("SELECT token FROM registry_ranking_leases WHERE registry_id = #{@registry.id}")
  end

  def expire_lease
    Package.connection.execute("UPDATE registry_ranking_leases SET expires_at = clock_timestamp() WHERE registry_id = #{@registry.id}")
  end

  test "a competing apply leaves the lock intact and previews remain available" do
    respond_with(rows)
    @publisher.expects(:check_replication!).with do
      owner = lease_token
      competitor = RegistryRankingPublisher.new(@registry)
      assert_match(/already running/, assert_raises(RuntimeError) { competitor.run(apply: true) }.message)
      assert_equal 0, competitor.run[:written]
      assert_equal owner, lease_token
      true
    end
    assert_equal 2, @publisher.run(apply: true)[:written]
    assert_nil lease_token
  end

  test "an expired publisher cannot overwrite a successor that left the package unchanged" do
    respond_with(rows)
    @publisher.expects(:check_replication!).with do
      expire_lease
      successor = RegistryRankingPublisher.new(@registry)
      successor.stubs(:check_replication!)
      unchanged = rows.map { |id, revision, *| [id, revision, "{}", "\\N", 0, 0] }
      respond_with(unchanged)
      assert_equal 0, successor.run(apply: true)[:written]
      true
    end
    assert_match(/lock lost/, assert_raises(RuntimeError) { @publisher.run(apply: true) }.message)
    refute @one.reload.critical
    assert @two.reload.critical
  end

  test "losing the lock stops the next batch without releasing its new owner" do
    respond_with(rows)
    successor = SecureRandom.uuid
    @publisher.expects(:sleep).once.with do
      Package.connection.execute("UPDATE registry_ranking_leases SET token = '#{successor}' WHERE registry_id = #{@registry.id}")
      true
    end
    stub_const(RegistryRankingPublisher, :BATCH_SIZE, 1) do
      assert_match(/lock lost/, assert_raises(RuntimeError) { @publisher.run(apply: true) }.message)
    end
    assert @one.reload.critical
    assert @two.reload.critical
    assert_equal successor, lease_token
  end

  test "each batch works after PostgreSQL discards session temporary tables" do
    respond_with(rows)
    @publisher.expects(:sleep).twice.with do
      Package.connection.execute("DISCARD TEMP")
      true
    end
    stub_const(RegistryRankingPublisher, :BATCH_SIZE, 1) do
      assert_equal 2, @publisher.run(apply: true)[:written]
    end
    assert @one.reload.critical
    refute @two.reload.critical
    assert_nil lease_token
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
