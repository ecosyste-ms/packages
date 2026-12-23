require "test_helper"

class RepositoryTagBackfillTest < ActiveSupport::TestCase
  setup do
    @directory = Dir.mktmpdir
    @checkpoint = File.join(@directory, "progress.json")
  end

  teardown { FileUtils.remove_entry(@directory) }

  def package(id, tags, date = "2026-01-01")
    metadata = { "id" => id, "last_synced_at" => "#{date}T00:00:00Z", "tags" => tags }
    Package.insert!({ repo_metadata: metadata }, returning: [:id]).rows.first.first
  end

  def run_backfill(**options)
    capture_io { RepositoryTagBackfill.new(@checkpoint).run(**options) }
  end

  test "resumes at the committed package and keeps the original upper bound" do
    first = package(1, [{ "name" => "v1" }])
    package(2, [{ "name" => "v2" }])
    run_backfill(batch_size: 1, max_batches: 1)
    assert_equal first, JSON.parse(File.read(@checkpoint)).fetch("after")
    assert_equal [1], Repository.pluck(:id)

    package(3, [])
    run_backfill
    assert_equal [1, 2], Repository.order(:id).pluck(:id)
    assert_equal "v2", Repository.find(2).tags.for_version("2").first.metadata["name"]
  end

  test "uses the newest tagged snapshot across batches without mixing tags or changing packages" do
    package(43, [{ "name" => "old" }, { "name" => "stale" }])
    tags = [{ "name" => "v1", "sha" => "abc" }, { "name" => "1" }]
    id = package(43, tags, "2026-02-01")
    package(43, [], "2026-03-01")
    package(43, [{ "name" => "older" }])
    run_backfill(batch_size: 1)

    repo = Repository.find(43)
    assert_equal tags, repo.tags.pluck(:metadata)
    assert_equal Package.find(id).repo_metadata.except("tags"), repo.metadata
    assert_equal tags, Package.find(id).repo_metadata["tags"]
    assert_nil repo.tags_synced_at
    assert_no_changes -> { repo.reload.updated_at } do
      capture_io { RepositoryTagBackfill.new(File.join(@directory, "repeat")).run }
    end
  end

  test "fills missing tags without replacing independently refreshed metadata" do
    repo = Repository.create!(id: 9, metadata: { "id" => 9, "owner" => "new" }, metadata_synced_at: Time.current)
    package(9, [{ "name" => "v1" }])
    run_backfill
    assert_equal "new", repo.reload.metadata["owner"]
    assert_equal ["1"], repo.tags.pluck(:version_number)
  end

  test "skips missing identities and malformed tags and protects live syncs" do
    Repository.create!(id: 9, tags_synced_at: Time.current)
    package(9, [{ "name" => "overwritten" }])
    package(nil, [{ "name" => "no-id" }])
    package(12, "invalid")
    package(12, [nil, 7, { "name" => 42 }, { "name" => "v2" }])
    package(13, [])
    run_backfill
    assert_equal [9, 12, 13], Repository.order(:id).pluck(:id)
    assert_equal [[12, "2"]], Tag.pluck(:repository_id, :version_number)
  end

  test "ties prefer more usable tags within and across batches" do
    one = [{ "name" => "v1" }]
    two = one + [{ "name" => "v2" }]
    package(8, one)
    package(8, two)
    package(9, one, "invalid")
    package(9, two, "invalid")
    run_backfill(batch_size: 3)

    assert_equal two, Repository.find(8).tags.pluck(:metadata)
    assert_equal two, Repository.find(9).tags.pluck(:metadata)
  end

  test "a failed tag write rolls back the batch and leaves the checkpoint unchanged" do
    package(1, [])
    package(2, [{ "name" => "v1" }])
    run_backfill(batch_size: 1, max_batches: 1)
    checkpoint = File.read(@checkpoint)
    Tag.stubs(:insert_all!).raises(ActiveRecord::StatementInvalid)
    assert_raises(ActiveRecord::StatementInvalid) { run_backfill }
    assert_equal checkpoint, File.read(@checkpoint)
    assert_not Repository.exists?(2)
  end
end
