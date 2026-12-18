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
    assert_not_nil repository.tags_synced_at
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
  end
end
