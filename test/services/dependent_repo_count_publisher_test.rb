require "test_helper"

class DependentRepoCountPublisherTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "rubygems.org", ecosystem: "RubyGems", url: "https://rubygems.org")
    @pkg = @registry.packages.create!(name: "example", ecosystem: "rubygems", dependent_repos_count: 5)
    @publisher = DependentRepoCountPublisher.new("rubygems")
    @publisher.stubs(:sleep)
    @publisher.stubs(:check_replication!)
    @publisher.stubs(:serving_uuid).returns("snapshot")
  end

  def export(*rows)
    @publisher.stubs(:connection).returns(Faraday.new(url: "http://counts.test"))
    stub_request(:post, "http://counts.test/?param_ecosystem=rubygems")
      .to_return(body: rows.map { |row| row.to_json + "\n" }.join)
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

  test "rejects duplicate names, overflow and a changed generation before writing" do
    export(["example", 1], ["example", 3])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 2**31])
    assert_raises(RuntimeError) { @publisher.run(apply: "snapshot") }
    export(["example", 1])
    @publisher.stubs(:serving_uuid).returns("snapshot", "snapshot", "replacement")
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
