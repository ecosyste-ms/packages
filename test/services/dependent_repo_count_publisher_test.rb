require "test_helper"

class DependentRepoCountPublisherTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create!(name: "rubygems.org", ecosystem: "RubyGems", url: "https://rubygems.org")
    @pkg = @registry.packages.create!(name: "example", ecosystem: "rubygems", dependent_repos_count: 5)
    @publisher = DependentRepoCountPublisher.new("rubygems")
    @publisher.stubs(:sleep)
    @publisher.stubs(:check_replication!)
    config = { "CLICKHOUSE_URL" => "https://counts.test", "REPOS_CLICKHOUSE_DATABASE" => "serving",
               "REPOS_CLICKHOUSE_USER" => "reader", "REPOS_CLICKHOUSE_PASSWORD" => "secret" }
    @previous = config.keys.to_h { |key| [key, ENV[key]] }
    ENV.update(config)
    clickhouse(/SELECT uuid/).to_return(body: "snapshot\n")
  end

  teardown do
    ENV.update(@previous)
  end

  def clickhouse(body, **params)
    stub_request(:post, "https://counts.test/").with(
      basic_auth: ["reader", "secret"], headers: { "X-ClickHouse-Database" => "serving" },
      query: { readonly: 1, **params }, body: body
    )
  end

  def export(*rows, total: rows.size)
    clickhouse(/SELECT count\(\) FROM/, param_ecosystem: "rubygems").to_return(body: total.to_s)
    clickhouse(/FORMAT JSONCompactEachRow/, param_ecosystem: "rubygems")
      .to_return(body: rows.map { |row| row.to_json + "\n" }.join.b)
  end

  test "count changes invalidate conditional package responses but replays keep the ETag" do
    @pkg.update_column(:updated_at, 1.day.ago)
    path = api_v1_registry_package_path(@registry, @pkg)
    get path
    assert_response :success
    etag = response.headers.fetch("ETag")
    export(["example", 12])
    @publisher.run(apply: "snapshot")
    get path, headers: { "If-None-Match" => etag }
    assert_response :success
    assert_equal 12, response.parsed_body.fetch("dependent_repos_count")
    updated = response.headers.fetch("ETag")
    @publisher.run(apply: "snapshot")
    get path, headers: { "If-None-Match" => updated }
    assert_response :not_modified
  end

  test "imports a multibyte name from a binary response" do
    @pkg.update_column(:name, "café")
    export(["café", 9])
    assert_equal 1, @publisher.run(apply: "snapshot")[:written]
    assert_equal 9, @pkg.reload.dependent_repos_count
  end

  test "a concurrent writer blocks apply but leaves previews available" do
    key = "dependent-repo-counts:#{@registry.id}"
    REDIS.set(key, "other", ex: 60)
    assert_match(/already running/, assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }.message)
    export(["example", 9])
    assert_equal 0, @publisher.run[:written]
    assert_equal "other", REDIS.get(key)
  ensure
    REDIS.del(key)
  end

  test "renews before a write and stops if another importer owns the next batch" do
    key = "dependent-repo-counts:#{@registry.id}"
    other = @registry.packages.create!(name: "other", ecosystem: "rubygems", dependent_repos_count: 3)
    export(["example", 9], ["other", 12])
    @publisher.expects(:check_replication!).twice.with do
      REDIS.get(key) == "successor" || REDIS.expire(key, 30)
    end
    @publisher.expects(:sleep).once.with do
      assert_operator REDIS.ttl(key), :>, 30
      REDIS.set(key, "successor", ex: 60)
    end
    stub_const(DependentCountWrites, :WRITE_SIZE, 1) do
      assert_match(/lock lost/, assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }.message)
    end
    assert_equal "successor", REDIS.get(key)
    assert_operator REDIS.ttl(key), :<=, 60
    assert_includes [[3, 9], [12, 5]], [other.reload.dependent_repos_count, @pkg.reload.dependent_repos_count]
  ensure
    REDIS.del(key)
  end

  test "rejects a truncated export ending on a complete line before writing" do
    export(["example", 9], total: 2)
    assert_match(/incomplete/, assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }.message)
    assert_equal 5, @pkg.reload.dependent_repos_count
    export(["example", 9])
    assert_equal 1, @publisher.run(apply: "snapshot")[:written]
  end

  test "refuses unexpected generations, missing tables and failed exports" do
    assert_raises(RuntimeError) { @publisher.run(apply: "other") }
    clickhouse(/SELECT uuid/).to_return({ body: "" }, { body: "snapshot" })
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 9])
    clickhouse(/FORMAT JSONCompactEachRow/, param_ecosystem: "rubygems").to_return(status: 503)
    assert_raises(Faraday::ServerError) { @publisher.run(apply: "snapshot") }
    assert_equal 5, @pkg.reload.dependent_repos_count
  end

  test "publishes exact names in one registry, leaving absent names and aliases alone" do
    other = Registry.create!(name: "gem.coop", ecosystem: "rubygems", url: "https://gem.coop")
    sibling = other.packages.create!(name: "example", ecosystem: "rubygems", dependent_repos_count: 7)
    absent = @registry.packages.create!(name: "NoMatch", ecosystem: "rubygems", dependent_repos_count: 9)
    added = @registry.packages.create!(name: "new", ecosystem: "rubygems", dependent_repos_count: nil, critical: true)
    export(["example", "2"], ["new", 501], ["nomatch", 3])
    report = @publisher.run
    assert_equal 1, report[:stats][:unmatched_names]
    assert_equal 1, report[:stats][:critical_changes]
    assert_equal 5, @pkg.reload.dependent_repos_count
    assert_nil added.reload.dependent_repos_count

    assert_equal 2, @publisher.run(apply: report[:serving_uuid])[:written]
    assert_equal [2, 501, 7, 9], [@pkg, added, sibling, absent].map { |pkg| pkg.reload.dependent_repos_count }
    assert_equal 0, @publisher.run(apply: "snapshot")[:written]
  end

  test "rejects empty, unsorted and invalid counts before writing" do
    export
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 2], ["aaa", 3])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 0])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", "bad"])
    assert_raises(ArgumentError) { @publisher.run(apply: "snapshot") }
    assert_equal 5, @pkg.reload.dependent_repos_count
  end

  test "rejects duplicate names, overflow and a changed generation before writing" do
    export(["example", 1], ["example", 3])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 2**31])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 1])
    clickhouse(/SELECT uuid/).to_return({ body: "snapshot" }, { body: "snapshot" }, { body: "replacement" })
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    assert_equal 5, @pkg.reload.dependent_repos_count
  end

  test "preserves concurrent changes and renames" do
    renamed = @registry.packages.create!(name: "before", ecosystem: "rubygems", dependent_repos_count: 4)
    export(["before", 1], ["example", 2])
    @publisher.expects(:check_replication!).with do
      renamed.update_column(:name, "after")
      @pkg.update_column(:dependent_repos_count, 8)
      true
    end
    assert_equal 2, @publisher.run(apply: "snapshot")[:conflicts]
    assert_equal [4, 8], [renamed, @pkg].map { |pkg| pkg.reload.dependent_repos_count }
  end
end
