require 'test_helper'

class MavenMirrorWorkerTest < ActiveSupport::TestCase
  setup do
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

  test 'a missing metadata file falls back to the Google directory listing' do
    stub_request(:get, @url).to_return(status: 404)
    stub_request(:get, "#{@base}/index.html").to_return(body: '<a href="1.0/">1.0/</a>')
    MavenMirrorWorker.new.perform(@registry.id, @package.id)
    assert_equal [[@registry.id, @package.name, true]], SyncPackageWorker.jobs.pluck('args')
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
