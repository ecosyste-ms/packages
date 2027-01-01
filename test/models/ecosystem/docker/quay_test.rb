require "test_helper"

class DockerQuayTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(name: 'quay.io', url: 'https://quay.io', ecosystem: 'docker', default: false)
    @ecosystem = @registry.ecosystem_instance
    @package = Package.new(ecosystem: 'docker', name: 'jupyter/scipy-notebook')
  end

  test 'ecosystem_instance is Quay' do
    assert_instance_of Ecosystem::Docker::Quay, @ecosystem
  end

  test 'registry_url' do
    assert_equal 'https://quay.io/repository/jupyter/scipy-notebook', @ecosystem.registry_url(@package)
  end

  test 'check_status_url' do
    assert_equal 'https://quay.io/api/v1/repository/jupyter/scipy-notebook?includeTags=false', @ecosystem.check_status_url(@package)
  end

  test 'install_command' do
    assert_equal 'docker pull quay.io/jupyter/scipy-notebook', @ecosystem.install_command(@package)
    assert_equal 'docker pull quay.io/jupyter/scipy-notebook:latest', @ecosystem.install_command(@package, 'latest')
  end

  test 'package_metadata' do
    stub_request(:get, "https://quay.io/api/v1/repository/jupyter/scipy-notebook?includeTags=false&includeStats=true")
      .to_return(status: 200, body: file_fixture('docker/quay/scipy-notebook.json'), headers: { 'content-type' => 'application/json' })
    pkg = @ecosystem.package_metadata('jupyter/scipy-notebook')

    assert_equal 'jupyter/scipy-notebook', pkg[:name]
    assert_equal 'jupyter', pkg[:namespace]
    assert_match(/Jupyter/, pkg[:description])
    assert_equal 'https://github.com/jupyter/docker-stacks', pkg[:repository_url]
    assert pkg[:downloads] > 0
    assert_equal 'last-90-days', pkg[:downloads_period]
    assert_nil pkg[:status]
  end

  test 'a failed metadata request reaches Sidekiq and a retry imports the image once' do
    @registry.save!
    url = 'https://quay.io/api/v1/repository/trice/ruby'
    stub_request(:get, url + '?includeTags=false&includeStats=true').to_timeout.then.to_return(
      { status: 503 }, { status: 403, body: '<html>Blocked</html>' }, { body: '<html>' }, { body: '{"name":"ruby"}' },
      { body: { namespace: 'trice', name: 'ruby', state: 'NORMAL' }.to_json }
    )
    stub_request(:get, url + '/tag/?limit=100&onlyActiveTags=true&page=1')
      .to_return(body: { page: 1, tags: [{ name: 'latest' }], has_additional: false }.to_json)

    5.times do
      assert_raises(Ecosystem::Base::CatalogUnavailable) { SyncPackageWorker.new.perform(@registry.id, 'trice/ruby') }
      assert_empty @registry.packages.reload
    end
    SyncPackageWorker.new.perform(@registry.id, 'trice/ruby')
    image = @registry.packages.reload.sole
    assert_equal 'trice/ruby', image.name
    assert_predicate image.last_synced_at, :present?
    assert_equal ['latest'], image.versions.pluck(:number)
  end

  test 'missing or inaccessible Quay images do not trigger retries' do
    @registry.save!
    [401, 403, 404, 410].each do |status|
      stub_request(:get, "https://quay.io/api/v1/repository/org/image#{status}?includeTags=false&includeStats=true")
        .to_return(status: status, body: { status: status, type: 'https://quay.io/api/v1/error/forbidden' }.to_json)
      refute SyncPackageWorker.new.perform(@registry.id, "org/image#{status}")
    end
    assert_empty @registry.packages
  end

  test 'metadata rate limits defer subsequent images without another request' do
    @registry.save!
    stub_request(:get, 'https://quay.io/api/v1/repository/org/one?includeTags=false&includeStats=true')
      .to_return(status: 429, headers: { 'Retry-After' => '600' })
    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, 'org/one') }
    assert_operator error.delay, :>=, 599
    deferred = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, 'org/two') }
    assert deferred.cooldown
    assert_operator deferred.delay, :>=, 599
  ensure
    REDIS.del(Ecosystem::Docker::Quay::API_COOLDOWN)
  end

  test 'status checks preserve removed images until Quay confirms they are available' do
    @registry.save!
    image = @registry.packages.create!(name: 'org/one', ecosystem: 'docker', status: 'removed')
    stub_request(:get, 'https://quay.io/api/v1/repository/org/one?includeTags=false&includeStats=true')
      .to_timeout.then.to_return({ status: 503 }, { status: 401 }, { body: '{}' },
                                 { body: '{"namespace":"org","name":"one"}' }, { status: 404 })
    %w[removed removed removed removed active removed].each do |status|
      CheckPackageStatusWorker.new.perform(@registry.id, image.id)
      assert_equal status, image.reload[:status]
    end
  end

  test 'a tag rate limit defers status checks and discovery without losing progress' do
    @registry.update!(metadata: { 'sync_missing_packages_cursor' => 'next' })
    url = 'https://quay.io/api/v1/repository/org/one'
    stub_request(:get, url + '?includeTags=false&includeStats=true').to_return(body: '{"namespace":"org","name":"one"}')
    stub_request(:get, url + '/tag/?limit=100&onlyActiveTags=true&page=1')
      .to_return(status: 429, headers: { 'Retry-After' => '600' })
    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, 'org/one') }
    assert_operator error.delay, :>=, 599
    image = @registry.packages.create!(name: 'org/two', ecosystem: 'docker', status: 'removed')
    deferred = assert_raises(Ecosystem::Base::RateLimited) { CheckPackageStatusWorker.new.perform(@registry.id, image.id) }
    assert deferred.cooldown
    assert_nil image.reload.last_status_checked_at
    assert_equal 'removed', image.status
    assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
    assert_equal 'next', @registry.reload.metadata['sync_missing_packages_cursor']
  ensure
    REDIS.del(Ecosystem::Docker::Quay::API_COOLDOWN)
  end

  test 'a discovery rate limit defers image syncs' do
    @registry.save!
    stub_request(:get, 'https://quay.io/api/v1/repository?public=true').to_return(status: 429)
    assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, 'org/one') }
    assert error.cooldown
  ensure
    REDIS.del(Ecosystem::Docker::Quay::API_COOLDOWN)
  end

  test 'versions_metadata' do
    stub_request(:get, "https://quay.io/api/v1/repository/jupyter/scipy-notebook/tag/?limit=100&onlyActiveTags=true&page=1")
      .to_return(status: 200, body: file_fixture('docker/quay/scipy-notebook-tags.json'), headers: { 'content-type' => 'application/json' })
    versions = @ecosystem.versions_metadata(name: 'jupyter/scipy-notebook')

    assert_equal 3, versions.length
    v = versions.first
    assert v[:number].present?
    assert v[:published_at].present?
    assert v[:metadata][:digest].start_with?('sha256:')
  end

  test 'sync retries an incomplete tag list and imports tags beyond page 20' do
    @registry.save!
    @package = @registry.packages.create!(name: @package.name, ecosystem: 'docker', last_synced_at: 2.days.ago)
    previous = @package.reload.last_synced_at
    stub_request(:get, "https://quay.io/api/v1/repository/jupyter/scipy-notebook?includeTags=false&includeStats=true")
      .to_return(body: file_fixture('docker/quay/scipy-notebook.json').read)
    failed = true
    stub_request(:get, %r{https://quay.io/api/v1/repository/jupyter/scipy-notebook/tag/}).to_return do |request|
      page = request.uri.query_values.fetch('page').to_i
      if failed && page == 2
        { status: 503, body: '{}' }
      else
        { body: { page: page, tags: [{ name: "v#{page}" }], has_additional: page < 21 }.to_json }
      end
    end

    assert_raises(Ecosystem::Base::CatalogUnavailable) { SyncPackageWorker.new.perform(@registry.id, @package.name, true) }
    assert_equal previous, @package.reload.last_synced_at
    assert_empty @package.versions

    failed = false
    SyncPackageWorker.new.perform(@registry.id, @package.name, true)
    assert_operator @package.reload.last_synced_at, :>, previous
    assert_equal 21, @package.versions.count
    assert @package.versions.exists?(number: 'v21')
  end

  test 'missing sync queues one page of new public images and resumes after a failed request' do
    @registry.update!(rate_limit: 2)
    @registry.packages.create!(ecosystem: 'docker', name: 'org/known')
    url = 'https://quay.io/api/v1/repository?public=true'
    image = { namespace: 'org', kind: 'image', is_public: true, name: 'one' }
    page = [image, image, image.merge(name: 'known'), image.merge(name: 'private', is_public: false),
            image.merge(name: 'chart', kind: 'application')]
    stub_request(:get, url).to_return(body: { repositories: page, next_page: 'a+b=' }.to_json)
    second = stub_request(:get, url + '&next_page=a%2Bb%3D')
      .to_return(status: 503).then.to_return(body: { repositories: [image.merge(name: 'two')] }.to_json)

    assert_equal 1, @registry.sync_missing_packages_async
    assert_not_requested second
    assert_equal [@registry.id, 'org/one'], SyncPackageWorker.jobs.last['args']
    assert_raises(Ecosystem::Base::CatalogUnavailable) { Registry.find(@registry.id).sync_missing_packages_async }
    assert_equal 1, Registry.find(@registry.id).sync_missing_packages_async
    assert_equal [@registry.id, 'org/two'], SyncPackageWorker.jobs.last['args']
    assert_nil @registry.reload.metadata['sync_missing_packages_cursor']
    assert_equal 2, @registry.rate_limit
  end

  test 'discovery advances past known images but rejects a repeated cursor' do
    @registry.save!
    @registry.packages.create!(ecosystem: 'docker', name: 'org/known')
    image = { namespace: 'org', kind: 'image', is_public: true, name: 'known' }
    url = 'https://quay.io/api/v1/repository?public=true'
    stub_request(:get, url).to_return(body: { repositories: [image], next_page: 'same' }.to_json)
    stub_request(:get, url + '&next_page=same')
      .to_return(body: { repositories: [image.merge(name: 'new')], next_page: 'same' }.to_json)
    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      assert_equal 0, @registry.sync_missing_packages_async
      assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
    end
    assert_equal 'same', @registry.reload.metadata.dig('sync_missing_packages_cursor', 'token')
  end

  test 'a silent restart picks up the fresh cursor without requeuing page one' do
    @registry.save!
    url = 'https://quay.io/api/v1/repository?public=true'
    image = { namespace: 'org', kind: 'image', is_public: true, name: 'one' }
    stub_request(:get, url).to_return(body: { repositories: [image], next_page: 'expired' }.to_json)
    stub_request(:get, url + '&next_page=expired').to_return(body: { repositories: [image], next_page: 'fresh' }.to_json)
    stub_request(:get, url + '&next_page=fresh').to_return(body: { repositories: [nil, {}, image.merge(name: 'two')] }.to_json)

    assert_equal 1, @registry.sync_missing_packages_async
    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      assert_equal 0, Registry.find(@registry.id).sync_missing_packages_async
    end
    assert_equal 1, Registry.find(@registry.id).sync_missing_packages_async
    assert_equal [@registry.id, 'org/two'], SyncPackageWorker.jobs.last['args']
    assert_nil @registry.reload.metadata['sync_missing_packages_cursor']
  end

  test 'transient errors preserve progress and an explicitly rejected cursor restarts discovery' do
    @registry.update!(metadata: { 'sync_missing_packages_cursor' => 'expired' })
    url = 'https://quay.io/api/v1/repository?public=true'
    stub_request(:get, url + '&next_page=expired').to_timeout.then.to_return(
      { body: '<html>' }, { body: '{}' }, { status: 400 }
    )
    stub_request(:get, url).to_return(body: { repositories: [] }.to_json)

    3.times do
      assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
      assert_equal 'expired', @registry.reload.metadata['sync_missing_packages_cursor']
    end
    assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
    assert_nil @registry.reload.metadata['sync_missing_packages_cursor']
    assert_equal 0, @registry.sync_missing_packages_async
  end

  test 'a cursor rejected after another caller advanced cannot clear newer progress' do
    @registry.update!(metadata: { 'sync_missing_packages_cursor' => 'expired' })
    Registry.find(@registry.id).merge_metadata_key('sync_missing_packages_cursor', 'newer')
    stub_request(:get, 'https://quay.io/api/v1/repository?public=true&next_page=expired').to_return(status: 410)
    assert_raises(Ecosystem::Base::CatalogUnavailable) { @registry.sync_missing_packages_async }
    assert_equal 'newer', @registry.reload.metadata['sync_missing_packages_cursor']
  end

  test 'discovery stops if the registry becomes read only during the request' do
    @registry.save!
    stub_request(:get, 'https://quay.io/api/v1/repository?public=true').to_return do
      Registry.find(@registry.id).merge_metadata_key('lifecycle', { 'status' => 'read_only' })
      image = { namespace: 'org', kind: 'image', is_public: true, name: 'one' }
      { body: { repositories: [image], next_page: 'next' }.to_json }
    end

    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      assert_equal 0, @registry.sync_missing_packages_async
    end
    assert_nil @registry.reload.metadata['sync_missing_packages_cursor']
  end

  test 'failed enqueue leaves the cursor on the same page' do
    @registry.save!
    image = { namespace: 'org', kind: 'image', is_public: true, name: 'new' }
    stub_request(:get, 'https://quay.io/api/v1/repository?public=true')
      .to_return(body: { repositories: [image], next_page: 'next' }.to_json)
    SyncPackageWorker.expects(:perform_bulk).raises(RuntimeError, 'queue unavailable')
    assert_raises(RuntimeError) { @registry.sync_missing_packages_async }
    assert_nil @registry.reload.metadata.to_h['sync_missing_packages_cursor']
  end

  test 'stale discovery cannot rewind the cursor or queue the same page again' do
    @registry.save!
    other = Registry.find(@registry.id)
    image = { namespace: 'org', kind: 'image', is_public: true, name: 'new' }
    stub_request(:get, 'https://quay.io/api/v1/repository?public=true')
      .to_return(body: { repositories: [image], next_page: 'next' }.to_json)
    other.merge_metadata_key('sync_missing_packages_cursor', 'newer')
    assert_no_difference -> { SyncPackageWorker.jobs.size } do
      assert_equal 0, @registry.sync_missing_packages_async
    end
    assert_equal 'newer', @registry.reload.metadata['sync_missing_packages_cursor']
  end

  test 'namespace_package_names paginates via next_page cursor' do
    stub_request(:get, "https://quay.io/api/v1/repository?public=true&namespace=foo")
      .to_return(status: 200, body: '{"repositories":[{"namespace":"foo","name":"a"}],"next_page":"CUR"}', headers: { 'content-type' => 'application/json' })
    stub_request(:get, "https://quay.io/api/v1/repository?public=true&namespace=foo&next_page=CUR")
      .to_return(status: 200, body: '{"repositories":[{"namespace":"foo","name":"b"}]}', headers: { 'content-type' => 'application/json' })

    assert_equal ['foo/a', 'foo/b'], @ecosystem.namespace_package_names('foo')
  end

  test 'all_package_names crawls public listing via next_page cursor' do
    stub_request(:get, "https://quay.io/api/v1/repository?public=true")
      .to_return(status: 200, body: '{"repositories":[{"namespace":"a","name":"x"},{"namespace":"b","name":"y"}],"next_page":"CUR1"}', headers: { 'content-type' => 'application/json' })
    stub_request(:get, "https://quay.io/api/v1/repository?public=true&next_page=CUR1")
      .to_return(status: 200, body: '{"repositories":[{"namespace":"c","name":"z"}]}', headers: { 'content-type' => 'application/json' })

    assert_equal ['a/x', 'b/y', 'c/z'], @ecosystem.all_package_names
  end
end
