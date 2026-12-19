require "test_helper"

class EmbeddedTagCleanupTest < ActiveSupport::TestCase
  def snapshot(repo_id, tags)
    id = Package.insert!({repository_id: repo_id, repo_metadata: {id: repo_id, tags: tags, other: {tags: [1], value: nil}}}, returning: [:id]).rows.first.first
    Package.find(id)
  end

  test "resumes after a committed range and keeps unrelated fields, timestamps and shared tags" do
    repo = Repository.create!(id: 42)
    repo.tags.create!(position: 0, metadata: {name: "v1"})
    first = snapshot(42, [{name: "v1"}])
    second = snapshot(nil, [])
    timestamp = first.updated_at
    Dir.mktmpdir do |dir|
      path = File.join(dir, "cleanup.json")
      capture_io { EmbeddedTagCleanup.new(path).run(batch_size: first.id, max_batches: 1) }
      assert_equal first.id, JSON.parse(File.read(path)).fetch("after")
      assert_equal first.repo_metadata.except("tags"), first.reload.repo_metadata
      assert_equal timestamp, first.updated_at
      assert_equal 42, first.repository_id
      assert_equal [{"name" => "v1"}], repo.tags.pluck(:metadata)
      assert_equal [], second.reload.repo_metadata.fetch("tags")
      later = snapshot(nil, [])
      capture_io { EmbeddedTagCleanup.new(path).run(delay: 0) }
      refute second.reload.repo_metadata.key?("tags")
      assert later.reload.repo_metadata.key?("tags")
    end
  end

  test "preserves unverified copies but accepts an authoritative empty refresh" do
    Repository.create!(id: 42)
    Repository.create!(id: 43, tags_synced_at: Time.current)
    unresolved = [nil, 41, 42, 43].map { |id| snapshot(id, [{name: "old"}]) }
    unresolved.last.update_column(:repository_id, 42)
    mismatched = snapshot(42, [{name: "old"}])
    mismatched.update_column(:repository_id, 43)
    cleared = snapshot(43, [{name: "old"}])
    Dir.mktmpdir do |dir|
      capture_io { EmbeddedTagCleanup.new(File.join(dir, "cleanup.json")).run(batch_size: cleared.id) }
    end
    (unresolved + [mismatched]).each { |pkg| assert_equal pkg.repo_metadata, pkg.reload.repo_metadata }
    refute cleared.reload.repo_metadata.key?("tags")
  end

  test "refuses an ID backfill checkpoint" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "ids.json")
      File.write(path, JSON.generate(after: 10, upper: 20))
      assert_raises(RuntimeError) { EmbeddedTagCleanup.new(path).run }
    end
  end
end
