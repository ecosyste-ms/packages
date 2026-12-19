require "test_helper"

class RepositoryIdBackfillTest < ActiveSupport::TestCase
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
