require 'test_helper'

class MavenMirrorWorkerTest < ActiveSupport::TestCase
  setup do
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: []))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: []))
    Sidekiq::Queue.stubs(:new).with('versions').returns(stub(latency: 0, size: 0, each: nil))
    Sidekiq::Queue.stubs(:new).with('critical').returns(stub(latency: 0))
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @registry = Registry.create!(name: 'repo1.maven.org', ecosystem: 'maven',
      url: 'https://maven-central.storage-download.googleapis.com/maven2', rate_limit: 2)
    @package = @registry.packages.create!(name: 'net.jcip:jcip-annotations', ecosystem: 'maven', last_synced_at: 1.hour.ago)
    @base = "#{@registry.url}/net/jcip/jcip-annotations"
    @url = "#{@base}/maven-metadata.xml"
    [MavenMirrorWorker, SyncPackageWorker, UpdateAdvisoriesWorker].each(&:clear)
  end

  teardown do
    [MavenMirrorWorker, SyncPackageWorker, UpdateAdvisoriesWorker].each(&:clear)
  end

  def metadata(*numbers)
    versions = numbers.map { |number| "<version>#{number}</version>" }.join
    "<metadata><versioning><versions>#{versions}</versions></versioning></metadata>"
  end

  test 'recent polling queues a missing intermediate release despite the cooldown' do
    @package.versions.create!(number: '2.0')
    stub_request(:get, @url).to_return(body: metadata('1.0', '2.0'), headers: { 'ETag' => '"one"' })
    stub_request(:get, "#{@base}/2.0/jcip-annotations-2.0.pom").to_return(status: 404)
    stub_request(:get, "#{@base}/1.0/jcip-annotations-1.0.pom").to_return(
      body: file_fixture('maven/jcip-annotations-1.0.pom'),
      headers: { 'x-goog-meta-last-modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' })
    stub_request(:get, "#{@base}/1.0/jcip-annotations-1.0.jar.sha1").to_return(status: 404)
    stub_request(:head, @url).to_return(status: 200)
    stub_request(:get, "#{@registry.url}/net/jcip/index.html").to_return(body: '<html></html>')

    Registry.sync_all_recently_updated_packages_async
    MavenMirrorWorker.new.perform(*MavenMirrorWorker.jobs.fetch(0)['args'])
    assert_equal [[@registry.id, @package.name, true]], SyncPackageWorker.jobs.pluck('args')
    SyncPackageWorker.new.perform(*SyncPackageWorker.jobs.first['args'])
    assert_equal %w[1.0 2.0], @package.versions.order(:number).pluck(:number)
  end

  test 'a listing-only release stays active after the full sync and remains eligible for polling' do
    stub_request(:get, @url).to_return(status: 404)
    stub_request(:head, @url).to_return(status: 404)
    stub_request(:get, "#{@base}/index.html").to_return(body: '<a href="1.0/">1.0/</a>')
    stub_request(:get, "#{@base}/1.0/jcip-annotations-1.0.pom").to_return(
      body: file_fixture('maven/jcip-annotations-1.0.pom'),
      headers: { 'x-goog-meta-last-modified' => 'Thu, 14 Aug 2008 02:49:00 GMT' })
    stub_request(:get, "#{@base}/1.0/jcip-annotations-1.0.jar.sha1").to_return(status: 404)
    stub_request(:get, "#{@registry.url}/net/jcip/index.html").to_return(body: '<html></html>')
    MavenMirrorWorker.new.perform(@registry.id, @package.id)
    SyncPackageWorker.new.perform(*SyncPackageWorker.jobs.fetch(0)['args'])
    assert_equal 'active', @package.reload[:status]
    assert_not_equal 'removed', @package.versions.find_by!(number: '1.0').status
    @registry.sync_recently_updated_packages_async
    assert_equal [[@registry.id, @package.id]], MavenMirrorWorker.jobs.pluck('args')
  end

  test 'Central status requires a missing directory before marking releases removed' do
    @package.update!(status: 'active')
    version = @package.versions.create!(number: '1.0')
    stub_request(:head, @url).to_return(status: 404)
    stub_request(:get, "#{@base}/index.html").to_return({ status: 503 }, { status: 404 })
    @package.check_status
    assert_equal 'active', @package.reload[:status]
    assert_not_equal 'removed', version.reload.status
    @package.check_status
    assert_equal 'removed', @package.reload.status
    assert_equal 'removed', version.reload.status
  end

  test 'mirror listing outages raise for retry while empty or missing directories finish normally' do
    stub_request(:get, @url).to_return(status: 404)
    listing = "#{@base}/index.html"
    stub_request(:get, listing).to_return(status: 503)
    worker = MavenMirrorWorker.new
    assert_raises(Ecosystem::Maven::ListingUnavailable) { worker.perform(@registry.id, @package.id) }
    stub_request(:get, listing).to_timeout
    assert_raises(Faraday::TimeoutError) { worker.perform(@registry.id, @package.id) }
    stub_request(:get, listing).to_return({ status: 200, body: '<a href="../">../</a>' }, { status: 404 })
    2.times { worker.perform(@registry.id, @package.id) }
    assert_empty SyncPackageWorker.jobs
  end

  test 'a missing POM can retry after a day and a new release does not have to wait' do
    stub_request(:get, @url).to_return(body: metadata('1.0', '2.0'))
    worker = MavenMirrorWorker.new
    worker.perform(@registry.id, @package.id)
    assert_equal 1, SyncPackageWorker.jobs.size
    SyncPackageWorker.clear
    @package.versions.create!(number: '1.0')

    travel 2.hours do
      worker.perform(@registry.id, @package.id)
      assert_empty SyncPackageWorker.jobs
    end
    travel 25.hours do
      worker.perform(@registry.id, @package.id)
      assert_equal 1, SyncPackageWorker.jobs.size
      SyncPackageWorker.clear
      stub_request(:get, @url).to_return(body: metadata('1.0', '2.0', '3.0'))
      worker.perform(@registry.id, @package.id)
      assert_equal 1, SyncPackageWorker.jobs.size
    end
  end

  test 'a rejected enqueue leaves the same missing release eligible for retry' do
    stub_request(:get, @url).to_return(body: metadata('1.0'))
    SyncPackageWorker.expects(:perform_async).with(@registry.id, @package.name, true).twice.returns(nil, 'jid')
    2.times { MavenMirrorWorker.new.perform(@registry.id, @package.id) }
  end

  test 'malformed and empty metadata cannot hide new directory entries behind a cached ETag' do
    @package.versions.create!(number: '1.0')
    stub_request(:get, @url).to_return({ body: '<metadata>', headers: { 'ETag' => 'bad' } },
                                      { body: metadata('1-SNAPSHOT'), headers: { 'ETag' => 'empty' } })
    listing = stub_request(:get, "#{@base}/index.html").to_return(
      { body: '<a href="1.0/">1.0/</a>' }, { body: '<a href="2.0/">2.0/</a>' })
    2.times { MavenMirrorWorker.new.perform(@registry.id, @package.id) }
    assert_requested listing, times: 2
    assert_not_requested(:get, @url) { |req| req.headers.key?('If-None-Match') }
    assert_equal [[@registry.id, @package.name, true]], SyncPackageWorker.jobs.pluck('args')
  end

  test 'a mirror outage raises for retry without requesting the directory' do
    stub_request(:get, @url).to_return(status: 503)
    assert_raises(RuntimeError) { MavenMirrorWorker.new.perform(@registry.id, @package.id) }
    assert_not_requested :get, "#{@base}/index.html"
  end

  test 'a backlog in either queue pauses the scan without moving either cursor' do
    @registry.sync_recently_updated_packages_async
    MavenMirrorWorker.clear
    cursor = @registry.metadata.fetch('maven_mirror_poll')
    next_package = @registry.packages.create!(name: 'org.example:next', ecosystem: 'maven', critical: true)
    versions = stub(latency: 901, size: 0, each: nil)
    critical = stub(latency: 901)
    Sidekiq::Queue.stubs(:new).with('versions').returns(versions)
    Sidekiq::Queue.stubs(:new).with('critical').returns(critical)
    [versions, critical].each do |queue|
      @registry.sync_recently_updated_packages_async
      assert_empty MavenMirrorWorker.jobs
      assert_equal cursor, @registry.reload.metadata.fetch('maven_mirror_poll')
      queue.stubs(:latency).returns(0)
    end
    @registry.sync_recently_updated_packages_async
    assert_equal [[@registry.id, next_package.id]], MavenMirrorWorker.jobs.pluck('args')
  end

  test 'a low latency sample cannot hide mirror checks already using this window' do
    @registry.merge_metadata_key('maven_mirror_poll', { 'critical' => 'org.example:lib3' })
    5.times { |i| @registry.packages.create!(name: "org.example:lib#{i}", ecosystem: 'maven') }
    check = lambda do |jid, at, registry_id = @registry.id|
      stub(klass: 'MavenMirrorWorker', jid: jid, args: [registry_id, 100 + jid], at: at)
    end
    queued = check.call(1, Time.current)
    versions = [queued, check.call(2, Time.current, @registry.id + 1), stub(klass: 'SyncPackageVersionWorker')]
    versions.stubs(:latency).returns(0)
    Sidekiq::Queue.stubs(:new).with('versions').returns(versions)
    Sidekiq::Queue.stubs(:new).with('critical').returns(stub(latency: 0))
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: [queued, check.call(3, 1.second.from_now)]))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: [check.call(4, 1.second.from_now), check.call(5, 1.hour.from_now)]))

    assert_equal 0, @registry.sync_recently_updated_packages_async(period: 2.seconds)
    assert_empty MavenMirrorWorker.jobs
    assert_equal({ 'critical' => 'org.example:lib3' }, @registry.reload.metadata['maven_mirror_poll'])

    @registry.sync_recently_updated_packages_async(period: 4.seconds)
    assert_equal 3, MavenMirrorWorker.jobs.size
    assert_equal 'org.example:lib1', @registry.reload.metadata.dig('maven_mirror_poll', 'all')
    assert_equal 'org.example:lib3', @registry.metadata.dig('maven_mirror_poll', 'critical')
  end

  test 'the poll skips an oversized versions queue without scanning it' do
    versions = stub(latency: 0, size: 10_001)
    versions.expects(:each).never
    Sidekiq::Queue.stubs(:new).with('versions').returns(versions)
    Sidekiq::Queue.stubs(:new).with('critical').returns(stub(latency: 0))
    assert_equal 0, @registry.sync_recently_updated_packages_async
    assert_empty MavenMirrorWorker.jobs
  end

  test 'only a complete local version set allows a conditional request' do
    stub_request(:get, @url).to_return(body: metadata('1.0', '2.0-SNAPSHOT'), headers: { 'ETag' => '"one"' })
    @package.versions.create!(number: '1.0')
    MavenMirrorWorker.new.perform(@registry.id, @package.id)
    conditional = stub_request(:get, @url).with(headers: { 'If-None-Match' => '"one"' }).to_return(status: 304)
    MavenMirrorWorker.new.perform(@registry.id, @package.id)
    assert_requested conditional
    assert_empty SyncPackageWorker.jobs
  end

  test 'the rolling scan wraps and checks critical packages ahead of the cursor' do
    packages = 20.times.map { |i| @registry.packages.create!(name: "com.example:lib#{i}", ecosystem: 'maven') }
    @package.update!(critical: true)
    @registry.sync_recently_updated_packages_async(period: 10.seconds)
    ids = MavenMirrorWorker.jobs.map { |job| job['args'].last }
    assert_equal 15, ids.size
    assert_includes ids, @package.id
    MavenMirrorWorker.clear
    @registry.sync_recently_updated_packages_async(period: 10.seconds)
    ids += MavenMirrorWorker.jobs.map { |job| job['args'].last }
    assert_empty packages.map(&:id) - ids
    MavenMirrorWorker.clear
    @registry.sync_recently_updated_packages_async(period: 10.seconds)
    assert_includes MavenMirrorWorker.jobs.pluck('args'), [@registry.id, packages.first.id]
  end

  test 'the hourly advisory scan checks the affected artifact without waiting for its turn' do
    advisory = { uuid: SecureRandom.uuid, updated_at: Time.current.iso8601,
      packages: [{ ecosystem: 'Maven', package_name: @package.name }] }
    stub_request(:get, %r{advisories\.ecosyste\.ms/api/v1/advisories\?updated_after=}).to_return(body: [advisory].to_json)
    Package.update_advisories
    assert_equal [[@registry.id, @package.id]], MavenMirrorWorker.jobs.pluck('args')
    assert_equal [[@package.id]], UpdateAdvisoriesWorker.jobs.pluck('args')
  end
end
