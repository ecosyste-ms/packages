require "test_helper"

class DailyDependentCountPublisherTest < ActiveSupport::TestCase
  setup do
    @publisher = DailyDependentCountPublisher.new
    @publisher.stubs(:serving_uuid).returns("today")
    @publisher.stubs(:sleep)
    @registry = Registry.create!(name: "crates.io", ecosystem: "cargo", url: "https://crates.io")
    @pkg = @registry.packages.create!(name: "rand", ecosystem: "cargo", dependent_packages_count: 5)
  end

  def snapshot(rows, fresh: 1)
    ClickhouseDependents.stubs(:query).with(regexp_matches(/min\(counted_at\)/)).returns([{ "fresh" => fresh }])
    ClickhouseDependents.stubs(:query).with(regexp_matches(/SELECT target AS id/)).returns(
      rows.map { |pkg, old, count| { "id" => pkg.id.to_s, "registry_id" => pkg.registry_id, "stored_count" => old, "historical" => count.to_s } }
    )
  end

  test "the daily run handles decreases, conflicts, Alpine counts and replays" do
    changed = @registry.packages.create!(name: "serde", ecosystem: "cargo", dependent_packages_count: 9)
    alpine = Registry.create!(name: "edge", ecosystem: "Alpine", url: "https://example.org")
                   .packages.create!(name: "lib", ecosystem: "alpine", dependent_packages_count: 2)
    snapshot([[@pkg, 5, 0], [changed, 3, 15], [alpine, 2, 8]])
    @publisher.expects(:check_replication!).once
    assert_equal 0, @publisher.run_daily[:written]
    assert_equal 5, @pkg.reload.dependent_packages_count
    report = @publisher.run_daily(apply: true)
    assert_equal 2, report[:written]
    assert_equal 1, report[:conflicts]
    assert_equal [0, 9, 8], [@pkg, changed, alpine].map { |pkg| pkg.reload.dependent_packages_count }
    assert_equal 0, @publisher.run_daily(apply: true)[:written]
  end

  test "counts for a package that moved registries are skipped" do
    snapshot([[@pkg, 5, 12]])
    other = Registry.create!(name: "other", ecosystem: "cargo", url: "https://example.com")
    @pkg.update_column(:registry_id, other.id)

    report = @publisher.run_daily(apply: true)
    assert_equal 1, report[:groups]["eligible"][:registry_mismatch]
    assert_equal 0, report[:written]
    assert_equal 5, @pkg.reload.dependent_packages_count
  end

  test "a stale or swapped generation cannot publish" do
    snapshot([[@pkg, 5, 12]], fresh: 0)
    assert_raises(RuntimeError) { @publisher.run_daily(apply: true) }
    snapshot([[@pkg, 5, 12]])
    @publisher.stubs(:serving_uuid).returns("today", "today", "tomorrow")
    assert_raises(RuntimeError) { @publisher.run_daily(apply: true) }
    assert_equal 5, @pkg.reload.dependent_packages_count
  end

  test "an unhealthy slot stops before the update" do
    snapshot([[@pkg, 5, 12]])
    @publisher.stubs(:check_replication!).raises("slot inactive")
    assert_raises(RuntimeError) { @publisher.run_daily(apply: true) }
    assert_equal 5, @pkg.reload.dependent_packages_count
  end
end
