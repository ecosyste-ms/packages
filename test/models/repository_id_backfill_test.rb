require "test_helper"

class RepositoryIdBackfillTest < ActiveSupport::TestCase
  test "retries the same range after lock conflicts and counts only successful batches" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "ids.json")
      File.write(path, JSON.generate(after: 250, upper: 750))
      runner = RepositoryIdBackfill.new(path)
      RepositoryIdBackfill.stubs(:sleep)
      runner.expects(:link).with(250, 500).times(3)
        .raises(ActiveRecord::LockWaitTimeout).then.raises(ActiveRecord::Deadlocked).then.returns(1)

      capture_io { runner.run(max_batches: 1) }
      assert_equal 500, JSON.parse(File.read(path)).fetch("after")
    end
  end

  test "leaves the checkpoint unchanged when lock retries run out" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "ids.json")
      File.write(path, JSON.generate(after: 250, upper: 500))
      runner = RepositoryIdBackfill.new(path)
      RepositoryIdBackfill.stubs(:sleep)
      runner.expects(:link).with(250, 500).times(6).raises(ActiveRecord::LockWaitTimeout)

      assert_raises(ActiveRecord::LockWaitTimeout) { capture_io { runner.run } }
      assert_equal 250, JSON.parse(File.read(path)).fetch("after")
    end
  end

  test "resumes within the original range and skips invalid IDs and linked packages" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "ids.json")
      ids = [5_000_000_000, 0, -1, "42", 2**63, nil, 9].map do |repo_id|
        Package.insert!({ repo_metadata: {id: repo_id} }, returning: [:id]).rows.first.first
      end
      timestamp = Package.find(ids.first).updated_at
      runner = RepositoryIdBackfill.new(path)
      capture_io { runner.run(batch_size: ids.first, max_batches: 1) }
      assert_equal 5_000_000_000, Package.find(ids.first).repository_id
      assert_equal timestamp, Package.find(ids.first).updated_at
      assert_nil Package.find(ids.last).repository_id
      Package.where(id: ids.second).update_all(repository_id: 11)
      later = Package.insert!({ repo_metadata: {id: 25} }, returning: [:id]).rows.first.first
      capture_io { runner.run(delay: 0) }
      assert_equal [5_000_000_000, 11, nil, nil, nil, nil, 9, nil], Package.order(:id).where(id: ids + [later]).pluck(:repository_id)
      assert_equal ids.last, JSON.parse(File.read(path)).fetch("after")
    end
  end
end
