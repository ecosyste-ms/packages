require 'test_helper'

class RepositoryPingTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @url = 'https://github.com/rust-random/rand'
    @id = @registry.id + 10_000_000_000
    @snapshot = { 'id' => @id, 'host' => { 'name' => 'GitHub' }, 'owner' => 'rust-random',
                  'full_name' => 'rust-random/rand', 'stargazers_count' => 123 }
    @first = create_package('rand')
    @second = create_package('rand_core')
    RefreshRepositoryWorker.clear
    @issues_url = 'https://issues.ecosyste.ms/api/v1/hosts/GitHub/repositories/rust-random/rand'
    @commits_url = 'https://commits.ecosyste.ms/api/v1/hosts/GitHub/repositories/rust-random/rand'
    @ping_keys = [@issues_url, @commits_url].map { |url| RepositoryPingCooldown.key("#{url}/ping") }
    REDIS.del(*@ping_keys)
  end

  teardown do
    REDIS.del(*@ping_keys)
  end

  def create_package(name, metadata = { 'id' => @id })
    @registry.packages.create!(name: name, ecosystem: 'cargo', repository_url: @url, repo_metadata: metadata)
  end

  def ping(id = @id)
    get ping_api_v1_packages_path(repository_url: @url.upcase, repository_id: id),
        headers: { 'User-Agent' => 'repos.ecosyste.ms' }
    assert_response :success
    assert_equal 'pong', response.parsed_body['message']
  end

  test 'one repository refresh updates linked packages and leaves discovery to package jobs' do
    unlinked = create_package('rand_chacha', {})
    SyncPackageByIdWorker.expects(:perform_async).with(@registry.id, unlinked.id).once
    UpdateRepoMetadataWorker.expects(:perform_async).with(unlinked.id).once
    ping
    assert_equal [[@id, @url.upcase]], RefreshRepositoryWorker.jobs.pluck('args')

    lookup = stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: @url }).to_return(body: @snapshot.to_json)
    tags = stub_request(:get, "https://repos.ecosyste.ms/api/v1/hosts/GitHub/repositories/rust-random/rand/tags?per_page=1000")
      .to_return(body: '[{"name":"v1.0"}]')
    owner = stub_request(:get, 'https://repos.ecosyste.ms/api/v1/hosts/GitHub/owners/rust-random')
      .to_return(body: '{"login":"rust-random"}')
    issue_ping = stub_request(:get, "#{@issues_url}/ping").to_return(body: '{}')
    commits = stub_request(:get, "#{@commits_url}/ping").to_return(body: '{}')
    stats = stub_request(:get, @issues_url).to_return(body: '{"issues_count":12}')

    RefreshRepositoryWorker.drain
    [lookup, tags, owner, issue_ping, commits, stats].each { |request| assert_requested request, times: 1 }
    repo = Repository.find(@id)
    assert_equal 123, repo.metadata['stargazers_count']
    assert_equal ['v1.0'], repo.tags.pluck(:metadata).pluck('name')
    [@first, @second].each do |package|
      assert_equal 'rust-random', package.reload.repo_metadata.dig('owner_record', 'login')
      assert_equal 123, package.repo_metadata['stargazers_count']
      assert_equal ['v1.0'], package.repo_metadata['tags'].pluck('name')
      assert_equal 12, package.issue_metadata['issues_count']
      assert_equal repo.metadata_synced_at, package.repo_metadata_updated_at
    end
    assert_nil unlinked.reload.repository_id
  end

  test 'repository and package workers share successful pings and retry only the failed service' do
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: @url }).to_return(body: @snapshot.to_json)
    stub_request(:get, %r{https://repos.ecosyste.ms/api/v1/hosts/}).to_return(status: 503)
    issues = stub_request(:get, "#{@issues_url}/ping").to_return({ status: 503 }, { body: '{}' })
    commits = stub_request(:get, "#{@commits_url}/ping").to_return(body: '{}')
    stats = stub_request(:get, @issues_url).to_return(body: '{"issues_count":12}')

    RefreshRepositoryWorker.new.perform(@id, @url)
    UpdateRepoMetadataWorker.new.perform(@first.id)
    UpdateRepoMetadataWorker.new.perform(@second.id)

    assert_requested issues, times: 2
    assert_requested commits, times: 1
    assert_requested stats, times: 3
    @ping_keys.each { |key| assert_in_delta 900, REDIS.ttl(key), 5 }
  end

  test 'an overlapping ping with different casing is suppressed until the cooldown expires' do
    @first.repo_metadata = @snapshot
    @second.repo_metadata = @snapshot.merge('full_name' => 'Rust-Random/Rand')
    request = stub_request(:get, "#{@commits_url}/ping").to_return do
      assert_in_delta 60, REDIS.ttl(@ping_keys.last), 5
      @second.ping_commits
      { status: 204 }
    end

    @first.ping_commits
    assert_in_delta 900, REDIS.ttl(@ping_keys.last), 5
    REDIS.expire(@ping_keys.last, 0)
    @first.ping_commits
    assert_requested request, times: 2
  end

  test 'missing repositories and rate limits suppress repeat pings for one minute' do
    @first.repo_metadata = @snapshot
    issues = stub_request(:get, "#{@issues_url}/ping").to_return(status: 404)
    commits = stub_request(:get, "#{@commits_url}/ping").to_return(status: 429)

    2.times do
      @first.ping_issues
      @first.ping_commits
    end

    assert_requested issues, times: 1
    assert_requested commits, times: 1
    @ping_keys.each { |key| assert_in_delta 60, REDIS.ttl(key), 5 }
  end

  test 'a timeout permits an immediate retry and a non-JSON success starts the cooldown' do
    @first.repo_metadata = @snapshot
    request = stub_request(:get, "#{@issues_url}/ping").to_timeout.then.to_return(body: 'pong')

    3.times { @first.ping_issues }

    assert_requested request, times: 2
    assert_in_delta 900, REDIS.ttl(@ping_keys.first), 5
  end

  test 'a failed Redis update leaves only the short reservation' do
    @first.repo_metadata = @snapshot
    REDIS.stubs(:eval).raises(Redis::CannotConnectError)
    request = stub_request(:get, "#{@issues_url}/ping").to_return(status: 503)
    @first.ping_issues
    assert_requested request, times: 1
    assert_in_delta 60, REDIS.ttl(@ping_keys.first), 5
  end

  test 'a late success cannot extend a newer reservation' do
    @first.repo_metadata = @snapshot
    stub_request(:get, "#{@issues_url}/ping").to_return do
      REDIS.set(@ping_keys.first, 'newer', ex: 30)
      { status: 200 }
    end

    @first.ping_issues
    assert_in_delta 30, REDIS.ttl(@ping_keys.first), 5
  end

  test 'a failed ping cannot release a newer reservation' do
    @first.repo_metadata = @snapshot
    request = stub_request(:get, "#{@issues_url}/ping").to_return do
      REDIS.set(@ping_keys.first, 'newer', ex: 900)
      { status: 503 }
    end

    @first.ping_issues
    @first.ping_issues
    assert_requested request, times: 1
  end

  test 'pings still reach the service when Redis is unavailable' do
    @first.repo_metadata = @snapshot
    REDIS.stubs(:set).raises(Redis::CannotConnectError)
    request = stub_request(:get, "#{@issues_url}/ping").to_return(body: '{}')
    @first.ping_issues
    assert_requested request
  end

  test 'a failed tag lookup keeps old tags and a concurrent relink skips the update' do
    @first.update!(repo_metadata: { 'id' => @id, 'tags' => [{ 'name' => 'old' }] })
    ping
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: @url }).to_return(body: @snapshot.to_json)
    stub_request(:get, %r{https://repos.ecosyste.ms/api/v1/hosts/}).to_return(status: 503)
    stub_request(:get, %r{https://commits.ecosyste.ms/}).to_return(body: '{}')
    stub_request(:get, %r{https://issues.ecosyste.ms/}).to_return do
      @second.update!(repository_url: 'https://github.com/example/other')
      { body: '{}' }
    end

    RefreshRepositoryWorker.drain
    assert_equal ['old'], @first.reload.repo_metadata['tags'].pluck('name')
    assert_equal 123, @first.repo_metadata['stargazers_count']
    assert_nil @second.reload.repo_metadata_updated_at
  end

  test 'fresh linked packages skip both queues while invalid ids retain the original behavior' do
    [@first, @second].each { |package| package.update!(repo_metadata_updated_at: 1.hour.ago) }
    SyncPackageByIdWorker.expects(:perform_async).never
    ping
    assert_empty RefreshRepositoryWorker.jobs
    SyncPackageByIdWorker.expects(:perform_async).twice
    ping('42oops')
    assert_empty RefreshRepositoryWorker.jobs
  end

  test 'a reassigned URL cannot replace the old repository snapshot' do
    ping
    assert_equal 1, RefreshRepositoryWorker.jobs.size
    stub_request(:get, 'https://repos.ecosyste.ms/api/v1/repositories/lookup')
      .with(query: { url: @url }).to_return(body: @snapshot.merge('id' => 43).to_json)
    RefreshRepositoryWorker.drain
    assert_nil @first.reload.repo_metadata_updated_at
    assert_equal @id, @second.reload.repository_id
    assert_not Repository.exists?(43)
  end
end
