require "test_helper"

class RepositoryRefreshTest < ActiveSupport::TestCase
  setup do
    registry = Registry.create!(name: 'npmjs.org', url: 'https://npmjs.org', ecosystem: 'npm')
    url = 'https://github.com/new/project'
    @package = registry.packages.create!(name: 'project', ecosystem: 'npm', repository_url: url,
      repo_metadata: { 'id' => 12, 'full_name' => 'old/project', 'owner' => 'old', 'host' => { 'name' => 'GitHub' } })
    @metadata = { 'id' => 34, 'full_name' => 'new/project', 'owner' => 'new', 'host' => { 'name' => 'GitHub' } }
    api = 'https://repos.ecosyste.ms/api/v1'
    stub_request(:get, "#{api}/repositories/lookup").with(query: { url: url }).to_return(body: @metadata.to_json)
    stub_request(:get, "#{api}/hosts/GitHub/owners/new").to_return(body: '{"login":"new"}')
    @tags = stub_request(:get, "#{api}/hosts/GitHub/repositories/new/project/tags?per_page=1000")
    %i[ping_issues ping_commits update_issue_metadata].each { |method| Package.any_instance.stubs(method) }
  end

  test "worker uses the new repository for both lookups and keeps the embedded tags" do
    tags = [{ 'name' => 'v2', 'sha' => 'abc' }, { 'name' => 'v1' }]
    @tags.to_return(body: tags.to_json)
    UpdateRepoMetadataWorker.new.perform(@package.id)

    repository = Repository.find(34)
    assert_equal @metadata.merge('owner_record' => { 'login' => 'new' }), repository.metadata
    assert_equal tags, repository.tags.pluck(:metadata)
    assert_equal repository.metadata.merge('tags' => tags), @package.reload.repo_metadata
    assert_equal repository.id, @package.repository_id
    assert_not_nil repository.tags_synced_at
    assert_equal repository.tags_synced_at, repository.metadata_synced_at
  end

  test "worker refreshes metadata when tags and owner fail and keeps the same owner's details" do
    previous = @metadata.merge('owner_record' => { 'login' => 'new' }, 'stargazers_count' => 1)
    repo = Repository.create!(id: 34, metadata: previous, tags_synced_at: 1.day.ago)
    repo.tags.create!(position: 0, metadata: { 'name' => 'v1' })
    @tags.to_return(status: 503)
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/hosts/GitHub/owners/new').to_return(status: 503)
    UpdateRepoMetadataWorker.new.perform(@package.id)
    assert_equal @metadata.merge('owner_record' => { 'login' => 'new' }), repo.reload.metadata
    assert_operator repo.metadata_synced_at, :>, repo.tags_synced_at
    assert_equal ['1'], repo.tags.pluck(:version_number)
    assert_empty @package.reload.repo_metadata['tags']
  end

  test "worker discards the previous owner's details after a transfer" do
    previous = @metadata.merge('owner' => 'old', 'owner_record' => { 'login' => 'old' })
    repo = Repository.create!(id: 34, metadata: previous)
    @tags.to_return(status: 503)
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/hosts/GitHub/owners/new').to_return(status: 503)
    UpdateRepoMetadataWorker.new.perform(@package.id)
    assert_equal @metadata, repo.reload.metadata
  end

  test "slower successful tags can fill a gap without undoing newer metadata" do
    newer = @metadata.merge('stargazers_count' => 99)
    repo = Repository.create!(id: 34, metadata: newer, metadata_synced_at: 1.minute.from_now)
    @tags.to_return(body: '[{"name":"v1"}]')
    UpdateRepoMetadataWorker.new.perform(@package.id)
    assert_equal newer, repo.reload.metadata
    assert_equal ['1'], repo.tags.pluck(:version_number)
    assert_operator repo.tags_synced_at, :<, repo.metadata_synced_at
  end

  test "failed refresh preserves tags while an empty response clears them" do
    @tags.to_return({ body: '[{"name":"v1"}]' }, { status: 503 }, { body: '[]' })
    @package.update_repo_metadata
    repository = Repository.find(34)
    synced = repository.tags_synced_at
    @package.update_repo_metadata
    assert_equal synced, repository.reload.tags_synced_at
    assert_equal [{ 'name' => 'v1' }], @package.reload.repo_metadata['tags']
    assert_equal 1, repository.tags.count
    @package.update_repo_metadata
    assert_empty repository.tags.reload
    assert_empty @package.reload.repo_metadata['tags']
  end

  test "a slower refresh cannot replace newer tags from another package" do
    repository = Repository.create!(id: 34, metadata: @metadata, tags_synced_at: 1.minute.from_now)
    repository.tags.create!(position: 0, metadata: { 'name' => 'v2' })
    @tags.to_return(body: '[{"name":"v1"}]')
    @package.update_repo_metadata
    assert_equal [{ 'name' => 'v2' }], repository.tags.reload.map(&:metadata)
    assert_equal [{ 'name' => 'v2' }], @package.reload.repo_metadata['tags']
  end

  test "an older empty lookup cannot suppress a successful refresh already in flight" do
    @tags.to_return(body: '[{"name":"v2"}]')
    @package.define_singleton_method(:fetch_repo_metadata) { Fiber.yield; {} }
    newer = Package.find(@package.id)
    newer.define_singleton_method(:fetch_repo_metadata) { Fiber.yield; super() }
    empty = Fiber.new { @package.update_repo_metadata }
    success = Fiber.new { newer.update_repo_metadata }

    empty.resume
    success.resume
    empty.resume
    assert_not_nil @package.reload.repo_metadata_updated_at
    success.resume

    assert_equal [{ 'name' => 'v2' }], @package.reload.repo_metadata['tags']
    assert_equal @package.repo_metadata['tags'], Repository.find(34).tags.pluck(:metadata)
  end

  test "a refresh finishing late cannot undo a newer refresh of the same package" do
    @tags.to_return(body: '[{"name":"v2"}]')
    @package.define_singleton_method(:fetch_tags) do |_metadata|
      UpdateRepoMetadataWorker.new.perform(id)
      [{ 'name' => 'v1' }]
    end
    @package.update_repo_metadata
    assert_equal [{ 'name' => 'v2' }], @package.reload.repo_metadata['tags']
    assert_equal @package.repo_metadata['tags'], Repository.find(34).tags.pluck(:metadata)
  end

  test "malformed entries remain in the API snapshot but do not block valid shared tags" do
    tags = [nil, { 'name' => 'v2' }, { 'name' => 1 }, { 'name' => 'v1' }]
    @tags.to_return(body: tags.to_json)
    UpdateRepoMetadataWorker.new.perform(@package.id)
    assert_equal tags, @package.reload.repo_metadata['tags']
    assert_equal tags.values_at(1, 3), Repository.find(34).tags.pluck(:metadata)
  end

  test "a lookup without a host leaves the tags key absent" do
    @package.stubs(:fetch_repo_metadata).returns(@metadata.except('host'))
    @package.update_repo_metadata
    assert_not @package.reload.repo_metadata.key?('tags')
    repo = Repository.find(34)
    assert_equal @metadata.except('host'), repo.metadata
    assert_not_nil repo.metadata_synced_at
    assert_nil repo.tags_synced_at
  end
end
