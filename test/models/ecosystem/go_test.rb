require "test_helper"
require "sidekiq/job_retry"
require "sidekiq/api"

class GoTest < ActiveSupport::TestCase
  setup do
    @original_go_proxy_url = ENV.delete('GO_PROXY_URL')
    @registry = Registry.new(default: true, name: 'proxy.golang.org', url: 'https://proxy.golang.org', ecosystem: 'Go')
    @ecosystem = Ecosystem::Go.new(@registry)
    @package = Package.new(ecosystem: 'Go', name: 'github.com/aws/smithy-go')
    @version = @package.versions.build(number: 'v1.11.1')
  end

  teardown do
    ENV['GO_PROXY_URL'] = @original_go_proxy_url
  end

  test 'historical refresh reserves capacity for releases and counts outstanding version jobs once' do
    @registry.rate_limit = 5
    @registry.save!
    6.times do |i|
      @registry.packages.create!(name: "example.org/mod#{i}", ecosystem: 'go', status: 'active', last_synced_at: 2.months.ago)
    end
    job = lambda do |jid, at, id = @registry.id|
      stub(jid: jid, klass: 'SyncPackageVersionWorker', args: [id, 'example.org/new', 'v1.0.0'], at: at)
    end
    queued = job.call('queued', Time.current)
    other = job.call('other', Time.current, @registry.id + 1)
    Sidekiq::Queue.stubs(:new).with('critical').returns([])
    waiting = stub(jid: 'old', klass: 'SyncPackageByIdWorker', args: [@registry.id, 42], queue: 'low')
    Sidekiq::Queue.stubs(:new).with('low').returns([waiting])
    Sidekiq::Queue.stubs(:new).with('versions').returns([queued, other])
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: [queued, job.call('scheduled', 1.second.from_now)]))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: [job.call('retry', 1.second.from_now), job.call('later', 1.hour.from_now)]))
    SyncPackageByIdWorker.clear

    @registry.sync_one_percent_of_packages(period: 2.seconds)
    assert_equal 4, SyncPackageByIdWorker.jobs.size
    assert_equal 10, @registry.sync_budget(2.seconds)
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages(period: 1.second)
    assert_equal 1, SyncPackageByIdWorker.jobs.size
    SyncPackageByIdWorker.clear
    @registry.rate_limit = 4
    @registry.sync_one_percent_of_packages(period: 1.second)
    assert_empty SyncPackageByIdWorker.jobs
  ensure
    SyncPackageByIdWorker.clear
  end

  test 'historical refresh skips a backed up versions queue before scanning it' do
    @registry.rate_limit = 5
    @registry.save!
    versions = stub(size: 10_001)
    versions.expects(:each).never
    Sidekiq::Queue.expects(:new).with('versions').returns(versions)
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages
    assert_empty SyncPackageByIdWorker.jobs
  ensure
    SyncPackageByIdWorker.clear
  end

  test 'unthrottled refresh ignores the versions queue' do
    @registry.save!
    @registry.packages.create!(name: 'example.org/old', ecosystem: 'go', status: 'active', last_synced_at: 2.months.ago)
    Sidekiq::Queue.expects(:new).with('versions').never
    Sidekiq::Queue.stubs(:new).with('low').returns([])
    Sidekiq::ScheduledSet.stubs(:new).returns(stub(scan: []))
    Sidekiq::RetrySet.stubs(:new).returns(stub(scan: []))
    SyncPackageByIdWorker.clear
    @registry.sync_one_percent_of_packages
    assert_equal 1, SyncPackageByIdWorker.jobs.size
  ensure
    SyncPackageByIdWorker.clear
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://pkg.go.dev/github.com/aws/smithy-go'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://pkg.go.dev/github.com/aws/smithy-go@v1.11.1'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.11.1.zip'
  end

  test 'download_url uses configured proxy' do
    ENV['GO_PROXY_URL'] = 'https://go-proxy.example.com/'

    download_url = @ecosystem.download_url(@package, @version)

    assert_equal download_url, 'https://go-proxy.example.com/github.com/aws/smithy-go/@v/v1.11.1.zip'
  end

  test 'download_url escapes uppercase version characters for the proxy' do
    version = @package.versions.build(number: 'v1.0.0-RC1')

    assert_equal 'https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.0.0-!r!c1.zip',
      @ecosystem.download_url(@package, version)
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "https://pkg.go.dev/github.com/aws/smithy-go#section-documentation"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "https://pkg.go.dev/github.com/aws/smithy-go@v1.11.1#section-documentation"
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'go get github.com/aws/smithy-go'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'go get github.com/aws/smithy-go@v1.11.1'
  end

  test 'check_status returns nil when fetch_package_metadata finds the module' do
    @ecosystem.expects(:fetch_package_metadata).with(@package.name).returns(name: @package.name, module: {})
    assert_nil @ecosystem.check_status(@package)
  end

  test 'check_status returns removed when fetch_package_metadata returns false' do
    @ecosystem.expects(:fetch_package_metadata).with(@package.name).returns(false)
    assert_equal 'removed', @ecosystem.check_status(@package)
  end

  test 'check_status after a failed sync makes no extra proxy requests' do
    stub_request(:get, %r{https://pkg\.go\.dev/v1/module/example\.com/gone}).to_return(status: 404)
    stub_request(:get, %r{https://pkg\.go\.dev/v1/package/example\.com/gone}).to_return(status: 404)
    latest = stub_request(:get, "https://proxy.golang.org/cached-only/example.com/gone/@latest").to_return(status: 404)
    list = stub_request(:get, "https://proxy.golang.org/cached-only/example.com/gone/@v/list").to_return(status: 404)

    assert_equal false, @ecosystem.fetch_package_metadata('example.com/gone')

    package = Package.new(name: 'example.com/gone', ecosystem: 'go')
    assert_equal 'removed', @ecosystem.check_status(package)
    assert_requested latest, times: 1
    assert_requested list, times: 1
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:golang/github.com/aws/smithy-go'
    assert Purl.parse(purl)
  end

  test 'non-github purl' do
    package = Package.new(ecosystem: 'Go', name: 'google.golang.org/genproto')
    purl = @ecosystem.purl(package)
    assert_equal purl, 'pkg:golang/google.golang.org/genproto'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:golang/github.com/aws/smithy-go@v1.11.1'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://index.golang.org/index")
      .to_return({ status: 200, body: file_fixture('go/index') })
    
    stub_request(:get, "https://index.golang.org/index?since=2019-04-18T02:07:41.336899Z")
      .to_return({ status: 200, body: file_fixture('go/index?since=2019-04-18T02:07:41.336899Z') })

    all_package_names = @ecosystem.all_package_names
  
    assert_equal all_package_names.length, 864
    assert_equal all_package_names.last, 'github.com/xenolf/lego'
  end

  test 'sync_missing_packages_async enqueues the latest indexed version for missing paths' do
    registry = Registry.create!(default: true, name: 'Go discovery', url: 'https://go-discovery.example', ecosystem: 'Go')
    registry.packages.create!(name: 'example.com/existing', ecosystem: 'go')
    cursor = {
      'timestamp' => '2026-08-09T00:00:00Z',
      'path' => 'example.com/cursor',
      'version' => 'v1.0.0'
    }
    registry.update!(metadata: { Ecosystem::Go::SYNC_MISSING_CURSOR_KEY => cursor })
    ecosystem = Ecosystem::Go.new(registry)
    body = [
      { 'Path' => 'example.com/cursor', 'Version' => 'v1.0.0', 'Timestamp' => '2026-08-09T00:00:00Z' },
      { 'Path' => 'example.com/existing', 'Version' => 'v1.1.0', 'Timestamp' => '2026-08-09T00:01:00Z' },
      { 'Path' => 'example.com/missing', 'Version' => 'v1.0.0', 'Timestamp' => '2026-08-09T00:02:00Z' },
      { 'Path' => 'example.com/missing', 'Version' => 'v1.1.0', 'Timestamp' => '2026-08-09T00:03:00Z' }
    ].map { |row| Oj.dump(row) }.join("\n")
    stub_request(:get, "https://index.golang.org/index?since=2026-08-09T00:00:00Z&limit=2000")
      .to_return(status: 200, body: body)
    SyncPackageVersionWorker.expects(:perform_bulk).with([
      [registry.id, 'example.com/missing', 'v1.1.0']
    ])

    assert_equal 1, ecosystem.sync_missing_packages_async
    assert_equal({
      'timestamp' => '2026-08-09T00:03:00Z',
      'path' => 'example.com/missing',
      'version' => 'v1.1.0'
    }, registry.reload.metadata[Ecosystem::Go::SYNC_MISSING_CURSOR_KEY])
  end

  test 'sync_missing_packages_async keeps the latest version across index pages' do
    registry = Registry.create!(default: true, name: 'Go paged discovery', url: 'https://go-paged-discovery.example', ecosystem: 'Go')
    ecosystem = Ecosystem::Go.new(registry)
    first_page = Ecosystem::Go::INDEX_PAGE_SIZE.times.map do |index|
      {
        'Path' => 'example.com/missing',
        'Version' => "v1.0.#{index}",
        'Timestamp' => (Time.utc(2026, 8, 9) + index.seconds).iso8601(9)
      }
    end
    last_row = {
      'Path' => 'example.com/missing',
      'Version' => 'v2.0.0',
      'Timestamp' => '2026-08-10T00:00:00Z'
    }
    ecosystem.stubs(:index_versions).returns(first_page, [last_row])
    SyncPackageVersionWorker.expects(:perform_bulk).with([
      [registry.id, 'example.com/missing', 'v2.0.0']
    ])

    assert_equal 1, ecosystem.sync_missing_packages_async
  end

  test 'sync_missing_packages_cursor starts one day ago' do
    travel_to Time.utc(2026, 8, 10, 12) do
      assert_equal({ 'timestamp' => '2026-08-09T12:00:00.000000000Z' }, @ecosystem.sync_missing_packages_cursor)
    end
  end

  test 'sync_missing_packages_async does not save its cursor when the index fails' do
    registry = Registry.create!(default: true, name: 'Go failed discovery', url: 'https://go-failed-discovery.example', ecosystem: 'Go')
    ecosystem = Ecosystem::Go.new(registry)
    stub_request(:get, %r{\Ahttps://index\.golang\.org/index\?.*\z})
      .to_return(status: 503, body: '')

    assert_equal 0, ecosystem.sync_missing_packages_async
    assert_nil registry.reload.metadata[Ecosystem::Go::SYNC_MISSING_CURSOR_KEY]
  end

  test 'recent sync queues versions past the first 100 names and retries the initial window' do
    @registry.save!
    @registry.packages.create!(name: 'example.com/101', ecosystem: 'go')
    rows = (1..101).map do |i|
      { 'Path' => "example.com/#{i}", 'Version' => 'v1.0.0', 'Timestamp' => (Time.utc(2026, 8, 9) + i.seconds).iso8601 }
    end
    rows << rows.last.merge('Version' => 'v0.0.0-20260809000000-123456789abc', 'Timestamp' => '2026-08-09T00:02:00Z')
    url = 'https://index.golang.org/index?since=2026-08-09T00:00:00.000000000Z&limit=2000'
    stub_request(:get, url).to_return(status: 503).then.to_return(body: rows.map(&:to_json).join("\n"))

    travel_to Time.utc(2026, 8, 9, 0, 15) do
      assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
    end
    travel_to Time.utc(2026, 8, 9, 0, 30) do
      @registry.reload.sync_recently_updated_packages_async
    end

    jobs = SyncPackageVersionWorker.jobs.map { |job| job['args'] }.select { |args| args.first == @registry.id }
    assert_equal rows.map { |row| [@registry.id, row['Path'], row['Version']] }, jobs
  ensure
    SyncPackageVersionWorker.clear
  end

  test 'recent sync resumes at the budget boundary and keeps distinct versions of known paths' do
    @registry.rate_limit = 1
    @registry.save!
    package = @registry.packages.create!(name: 'example.com/known', ecosystem: 'go')
    package.versions.create!(number: 'v1.0.0')
    rows = %w[v1.0.0 v1.0.1 v1.0.2 v1.0.3].each_with_index.map do |version, i|
      { 'Path' => package.name, 'Version' => version, 'Timestamp' => Time.utc(2026, 8, 9, 1, 0, i).iso8601 }
    end
    # Some responses repeat the event at the cursor.
    @registry.ecosystem_instance.stubs(:index_versions).returns(rows, rows.last(2), [rows.last])
    SyncPackageVersionWorker.expects(:perform_bulk).with([
      [@registry.id, package.name, 'v1.0.1'], [@registry.id, package.name, 'v1.0.2']
    ]).returns(%w[job1 job2])
    SyncPackageVersionWorker.expects(:perform_bulk).with([[@registry.id, package.name, 'v1.0.3']]).returns(['job3'])

    @registry.sync_recently_updated_packages_async(period: 3.seconds)
    assert_equal 'v1.0.2', @registry.metadata.dig('sync_recent_packages_cursor', 'version')
    @registry.sync_recently_updated_packages_async(period: 3.seconds)
    @registry.sync_recently_updated_packages_async(period: 3.seconds)
    assert_equal 'v1.0.3', @registry.reload.metadata.dig('sync_recent_packages_cursor', 'version')
    assert_equal 1, @registry.rate_limit
  end

  test 'recent sync follows a full page and advances past a duplicate job' do
    @registry.rate_limit = 5
    @registry.save!
    rows = Ecosystem::Go::INDEX_PAGE_SIZE.times.map do |i|
      { 'Path' => "example.com/#{i}", 'Version' => 'v1.0.0', 'Timestamp' => (Time.utc(2026, 8, 9) + i.seconds).iso8601 }
    end
    last = { 'Path' => 'example.com/next', 'Version' => 'v1.0.1', 'Timestamp' => '2026-08-10T00:00:00Z' }
    stub_request(:get, %r{\Ahttps://index\.golang\.org/index\?}).to_return(body: rows.map(&:to_json).join("\n"))
    stub_request(:get, "https://index.golang.org/index?since=#{rows.last['Timestamp']}&limit=2000")
      .to_return(body: last.to_json)
    SyncPackageVersionWorker.expects(:perform_bulk).times(3).returns(Array.new(1_000, 'jid'), Array.new(1_000, 'jid'), [nil])

    @registry.sync_recently_updated_packages_async
    assert_equal last['Path'], @registry.reload.metadata.dig('sync_recent_packages_cursor', 'path')
  end

  test 'recent sync advances past a mix of newly queued and duplicate versions' do
    @registry.save!
    rows = %w[v1.0.0 v1.0.1].each_with_index.map do |version, i|
      { 'Path' => 'example.com/module', 'Version' => version, 'Timestamp' => Time.utc(2026, 8, 9, 1, 0, i).iso8601 }
    end
    @registry.ecosystem_instance.stubs(:index_versions).returns(rows)
    SyncPackageVersionWorker.expects(:perform_bulk).with([
      [@registry.id, 'example.com/module', 'v1.0.0'], [@registry.id, 'example.com/module', 'v1.0.1']
    ]).returns(['jid', nil])

    @registry.sync_recently_updated_packages_async
    assert_equal 'v1.0.1', @registry.reload.metadata.dig('sync_recent_packages_cursor', 'version')
  end

  test 'recent sync retries the same batch after an invalid bulk response or Redis error' do
    cursor = { 'timestamp' => '2026-08-09T00:00:00Z' }
    @registry.update!(metadata: { 'sync_recent_packages_cursor' => cursor })
    row = { 'Path' => 'example.com/next', 'Version' => 'v1.0.1', 'Timestamp' => '2026-08-09T00:01:00Z' }
    @registry.ecosystem_instance.stubs(:index_versions).with(cursor).returns([row])
    jobs = [[@registry.id, row['Path'], row['Version']]]

    [nil, [], %w[jid1 jid2]].each do |result|
      SyncPackageVersionWorker.expects(:perform_bulk).with(jobs).returns(result)
      assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
      assert_equal cursor, @registry.reload.metadata['sync_recent_packages_cursor']
    end

    SyncPackageVersionWorker.expects(:perform_bulk).with(jobs).raises(Redis::CannotConnectError)
    assert_raises(Redis::CannotConnectError) { @registry.sync_recently_updated_packages_async }
    assert_equal cursor, @registry.reload.metadata['sync_recent_packages_cursor']

    SyncPackageVersionWorker.expects(:perform_bulk).with(jobs).returns(['jid'])
    @registry.sync_recently_updated_packages_async
    assert_equal row['Path'], @registry.reload.metadata.dig('sync_recent_packages_cursor', 'path')
  end

  test 'recent and missing scans preserve both cursors even on stale registry instances' do
    @registry.save!
    other = Registry.find(@registry.id)
    row = { 'Path' => 'example.com/a', 'Version' => 'v1.0.0', 'Timestamp' => '2026-08-10T01:00:00Z' }
    @registry.ecosystem_instance.stubs(:index_versions).returns([row])
    SyncPackageVersionWorker.expects(:perform_bulk).returns(['job'])
    @registry.sync_recently_updated_packages_async
    other.ecosystem_instance.save_sync_missing_packages_cursor({ 'timestamp' => '2026-08-09T00:00:00Z' })

    assert_equal row['Timestamp'], @registry.reload.metadata.dig('sync_recent_packages_cursor', 'timestamp')
    assert_equal '2026-08-09T00:00:00Z', @registry.metadata.dig('sync_missing_packages_cursor', 'timestamp')
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://index.golang.org/index?since=#{Time.now.utc.beginning_of_day.to_fs(:iso8601)}")
      .to_return({ status: 200, body: file_fixture('go/index') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 864
    assert_equal recently_updated_package_names.last, 'github.com/xenolf/lego'
  end

  test 'package_metadata' do
    stub_request(:get, "https://pkg.go.dev/v1/module/github.com/aws/smithy-go?licenses=true")
      .to_return({ status: 200, body: file_fixture('go/api_module_smithy-go.json') })
    stub_request(:get, "https://pkg.go.dev/v1/package/github.com/aws/smithy-go")
      .to_return({ status: 200, body: file_fixture('go/api_package_smithy-go.json') })
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.25.1.mod")
      .to_return(body: "module github.com/aws/smithy-go\n")
    package_metadata = @ecosystem.package_metadata('github.com/aws/smithy-go')

    assert_equal package_metadata[:name], "github.com/aws/smithy-go"
    assert_equal package_metadata[:description], "Package smithy provides the core components for a Smithy SDK."
    assert_equal package_metadata[:homepage], "https://github.com/aws/smithy-go"
    assert_equal package_metadata[:licenses], "Apache-2.0"
    assert_equal package_metadata[:repository_url], "https://github.com/aws/smithy-go"
    assert_nil package_metadata[:keywords_array]
    assert_equal package_metadata[:namespace], "github.com/aws"
  end

  test 'package_metadata falls back to proxy when API misses' do
    stub_request(:get, "https://pkg.go.dev/v1/module/github.com/aws/smithy-go?licenses=true")
      .to_return({ status: 404, body: '{"code":404,"message":"not found"}' })
    stub_request(:get, "https://pkg.go.dev/v1/package/github.com/aws/smithy-go")
      .to_return({ status: 404, body: '{"code":404,"message":"not found"}' })
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@latest")
      .to_return(body: { Version: 'v1.9.0' }.to_json)
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.9.0.mod")
      .to_return(body: file_fixture('go/v1.9.0.mod'))
    package_metadata = @ecosystem.package_metadata('github.com/aws/smithy-go')

    assert_equal package_metadata[:name], "github.com/aws/smithy-go"
    assert_equal package_metadata[:repository_url], "https://github.com/aws/smithy-go"
  end

  test 'ordinary sync rejects a fork even when pkgsite lists the fork as a module' do
    @registry.save!
    name = 'github.com/example/fork'
    stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true")
      .to_return(body: { path: name, version: 'v1.0.0' }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/package/#{name}").to_return(status: 404)
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/v1.0.0.mod")
      .to_return(body: "module github.com/upstream/project\n")
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/list").to_return(body: "v1.0.0\n")

    SyncPackageWorker.new.perform(@registry.id, name, true)

    assert_not @registry.packages.exists?(name: name)
  end

  test 'proxy fallback cannot import an alias or mark an existing package removed' do
    @registry.save!
    name = 'example.com/other'
    package = @registry.packages.create!(name: name, ecosystem: 'go', status: 'active')
    stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true").to_return(status: 404)
    stub_request(:get, "https://pkg.go.dev/v1/package/#{name}")
      .to_return(body: { modulePath: 'example.com/ot', version: 'v1.0.0' }.to_json)
    proxy = "https://proxy.golang.org/cached-only/#{name}"
    stub_request(:get, "#{proxy}/@latest").to_return(body: { Version: 'v1.0.0' }.to_json)
    stub_request(:get, "#{proxy}/@v/v1.0.0.mod").to_return(body: "module example.com/ot\n")
    stub_request(:get, "#{proxy}/@v/list").to_return(body: "v1.0.0\n")

    assert_not @registry.sync_package(name, force: true)
    package.check_status
    assert_equal 'active', Package.where(id: package.id).pick(:status)
    assert_empty package.versions
  end

  test 'missing proxy latest leaves an existing status unchanged when tags still exist' do
    @registry.save!
    package = @registry.packages.create!(name: 'example.org/old', ecosystem: 'go', status: 'deprecated')
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    proxy = "https://proxy.golang.org/cached-only/#{package.name}"
    stub_request(:get, "#{proxy}/@latest").to_return(status: 404)
    stub_request(:get, "#{proxy}/@v/list").to_return(body: "v1.0.0\n")

    package.check_status

    assert_equal 'deprecated', package.reload.status
  end

  test 'standard library packages sync through std without proxy manifests' do
    @registry.save!
    api = 'https://pkg.go.dev/v1'
    version = 'v1.23.0'
    stub_request(:get, "#{api}/module/net/http?licenses=true").to_return(status: 400)
    stub_request(:get, "#{api}/package/net/http")
      .to_return(body: { path: 'net/http', modulePath: 'std', version: version, isStandardLibrary: true }.to_json)
    stub_request(:get, "#{api}/module/std?licenses=true")
      .to_return(body: { path: 'std', version: version, isStandardLibrary: true }.to_json)
    stub_request(:get, "#{api}/package/std").to_return(status: 404)
    stub_request(:get, "#{api}/versions/std?limit=1000")
      .to_return(body: { items: [{ modulePath: 'std', version: version, commitTime: '2024-08-13T00:00:00Z' }] }.to_json)

    %w[std net/http].each do |name|
      SyncPackageWorker.new.perform(@registry.id, name, true)
      package = @registry.packages.find_by!(name: name)
      assert_equal 'active', package.read_attribute(:status)
      assert_equal [version], package.versions.pluck(:number)
      assert_equal 'std', @ecosystem.module_path_for(package)
    end
  end

  test 'proxy discovery can recover an older release after a module rename' do
    @registry.save!
    name = 'example.org/old'
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    Ecosystem::Go.any_instance.stubs(:fetch_all_versions).returns([])
    proxy = "https://proxy.golang.org/cached-only/#{name}"
    stub_request(:get, "#{proxy}/@latest").to_return(body: { Version: 'v1.11.0' }.to_json)
    stub_request(:get, "#{proxy}/@v/list").to_return(body: "v1.9.0\nv1.11.0\nv1.10.0\n")
    stub_request(:get, %r{\A#{Regexp.escape(proxy)}/@v/[^/]+\.info\z}).to_return(body: { Time: '2026-01-01T00:00:00Z' }.to_json)
    stub_request(:get, "#{proxy}/@v/v1.11.0.mod").to_return(body: "module example.org/new\n")
    stub_request(:get, "#{proxy}/@v/v1.10.0.mod").to_return(body: "module #{name}\nrequire example.org/shared v1.0.0\n")
    stub_request(:get, "#{proxy}/@v/v1.9.0.mod").to_return(body: "module example.org/other\n")

    package = @registry.sync_package(name, force: true)

    assert_equal ['v1.10.0'], package.versions.pluck(:number)
    assert_equal ['example.org/shared'], package.versions.first.dependencies.pluck(:package_name)
  end

  test 'temporary manifest failures leave the package status unchanged' do
    @registry.save!
    package = @registry.packages.create!(name: 'example.org/old', ecosystem: 'go', status: 'deprecated')
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(module: { 'version' => 'v1.0.0' })
    stub_request(:get, 'https://proxy.golang.org/cached-only/example.org/old/@v/v1.0.0.mod').to_return(status: 503)

    package.check_status

    assert_equal 'deprecated', package.reload.status
  end

  test 'package_metadata rejects an indexed version with an alternative module path' do
    name = 'github.com/googlecloudplatform/professional-services/tools/lambda-compat'
    version = 'v0.0.0-20260810161643-097856497a66'
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.mod")
      .to_return(status: 200, body: "module github.com/GoogleCloudPlatform/professional-services/tools/lambda-compat\n")

    assert_equal false, @ecosystem.package_metadata(name, version: version)
  end

  test 'package_metadata accepts an exact indexed version when the version list is empty' do
    name = 'github.com/example/pseudo-only'
    version = 'v0.0.0-20260810161643-097856497a66'
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.mod")
      .to_return(status: 200, body: "module #{name}\n")
    stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true")
      .to_return(status: 404, body: '{"code":404,"message":"not found"}')
    stub_request(:get, "https://pkg.go.dev/v1/package/#{name}")
      .to_return(status: 404, body: '{"code":404,"message":"not found"}')

    package_metadata = @ecosystem.package_metadata(name, version: version)

    assert_equal name, package_metadata[:name]
    assert_equal version, package_metadata[:version]
    assert_equal "https://#{name}", package_metadata[:repository_url]
  end

  test 'versions_metadata' do
    stub_request(:get, %r{\Ahttps://proxy\.golang\.org/cached-only/github\.com/aws/smithy-go/@v/[^/]+\.mod\z})
      .to_return(body: file_fixture('go/v1.9.0.mod'))
    stub_request(:get, "https://pkg.go.dev/v1/versions/github.com/aws/smithy-go?limit=1000")
      .to_return({ status: 200, body: file_fixture('go/api_versions_smithy-go.json') })

    versions_metadata = @ecosystem.versions_metadata({ name: 'github.com/aws/smithy-go' })

    assert_equal versions_metadata.length, 57
    assert_equal versions_metadata.first, { number: "v1.25.1", published_at: "2026-04-23T17:02:33Z", status: nil }
  end

  test 'versions_metadata skips existing versions but re-emits retracted ones' do
    body = Oj.dump({
      'items' => [
        { 'modulePath' => 'github.com/aws/smithy-go', 'version' => 'v1.0.0', 'commitTime' => '2021-01-01T00:00:00Z', 'retracted' => false, 'deprecated' => false },
        { 'modulePath' => 'github.com/aws/smithy-go', 'version' => 'v0.9.0', 'commitTime' => '2020-12-01T00:00:00Z', 'retracted' => true, 'deprecated' => false },
        { 'modulePath' => 'github.com/aws/smithy-go/v2', 'version' => 'v2.0.0', 'commitTime' => '2022-01-01T00:00:00Z', 'retracted' => false, 'deprecated' => false }
      ]
    })
    stub_request(:get, "https://pkg.go.dev/v1/versions/github.com/aws/smithy-go?limit=1000")
      .to_return({ status: 200, body: body })

    versions_metadata = @ecosystem.versions_metadata({ name: 'github.com/aws/smithy-go' }, ['v1.0.0', 'v0.9.0'])

    assert_equal versions_metadata, [{ number: "v0.9.0", published_at: "2020-12-01T00:00:00Z", status: "retracted" }]
  end

  test 'indexed sync stores requirements from the validated go.mod even when the module replaces them' do
    @registry.save!
    name = @package.name
    version = 'v1.9.0'
    url = "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.mod"
    manifest = <<~MOD
      module #{name}

      require (
        github.com/google/go-cmp v0.5.4
        example.org/shared v1.2.3 // indirect
      )

      replace (
        example.org/shared => ../../shared
        github.com/google/go-cmp v0.5.4 => example.org/fork v0.6.0
        example.org/unused => ./unused
      )
    MOD
    stub_request(:get, url).to_return(body: manifest).then.to_return(status: 503)
    ecosystem = @registry.ecosystem_instance
    ecosystem.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    ecosystem.stubs(:fetch_all_versions).returns([
      { 'modulePath' => name, 'version' => version, 'commitTime' => '2022-01-01T00:00:00Z' }
    ])
    Package.any_instance.stubs(:check_status)

    package = @registry.sync_package(name, version: version)

    dependencies = package.versions.find_by!(number: version).dependencies
    assert_equal [['example.org/shared', 'v1.2.3'], ['github.com/google/go-cmp', 'v0.5.4']],
                 dependencies.order(:package_name).pluck(:package_name, :requirements)
    assert_requested(:get, url, times: 1)
  end

  test 'indexed import skips a version filled by another sync during dependency extraction' do
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go')
    versions = %w[v1.1.0 v1.2.0].map { |v| { 'modulePath' => name, 'version' => v } }
    Ecosystem::Go.any_instance.stubs(:fetch_all_versions).returns(versions)
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    Package.any_instance.stubs(:check_status)
    proxy = "https://proxy.golang.org/cached-only/#{name}/@v"
    stub_request(:get, "#{proxy}/v1.1.0.mod").to_return(body: "module #{name}\nrequire example.org/shared v1.0.0\n")
    Registry.stubs(:find_by_id).with(@registry.id).returns(@registry)
    @registry.ecosystem_instance.define_singleton_method(:dependencies_metadata) do |path, number, metadata|
      if number == 'v1.1.0'
        version = package.versions.find_by!(number: number)
        version.dependencies.create!(package_name: 'example.org/shared', requirements: 'v1.0.0', kind: 'runtime', ecosystem: 'go')
      end
      super(path, number, metadata)
    end
    names = Array.new(101) { |i| "example.org/module#{i}" }
    manifest = names.map { |dep| "require #{dep} v1.0.0" }.join("\n")
    stub_request(:get, "#{proxy}/v1.2.0.mod").to_return(body: "module #{name}\n#{manifest}\n")

    SyncPackageVersionWorker.new.perform(@registry.id, name, 'v1.2.0')

    assert_equal ['example.org/shared'], package.versions.find_by!(number: 'v1.1.0').dependencies.pluck(:package_name)
    assert_equal names.sort, package.versions.find_by!(number: 'v1.2.0').dependencies.order(:package_name).pluck(:package_name)
  end

  test 'an indexed release of a known module fetches only that release and leaves gaps to full syncs' do
    freeze_time
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go', last_synced_at: 10.minutes.ago)
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_sync_interval_seconds' }
    Appsignal.expects(:add_distribution_value).with('registry_sync_interval_seconds', 600,
                                                   ecosystem: 'go', source: 'version', tier: 'regular')
    old = package.versions.create!(number: 'v1.0.0', registry_id: @registry.id)
    proxy = "https://proxy.golang.org/cached-only/#{name}/@v"
    historical = stub_request(:get, "#{proxy}/v1.0.0.mod").to_return(body: file_fixture('go/v1.9.0.mod'))
    %w[v1.1.0 v1.2.0 v1.3.0].each do |number|
      stub_request(:get, "#{proxy}/#{number}.mod").to_return(body: file_fixture('go/v1.9.0.mod'))
    end
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    Package.any_instance.stubs(:check_status)
    stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?version=v1.2.0")
      .to_return(body: { path: name, version: 'v1.2.0', retracted: true, commitTime: '2025-01-01T00:00:00Z' }.to_json)

    SyncPackageVersionWorker.new.perform(@registry.id, name, 'v1.2.0')

    assert_not_requested historical
    assert_not_requested :get, %r{/v1/versions/}
    assert_requested :get, "#{proxy}/v1.2.0.mod", times: 1
    assert_equal ['v1.2.0'], package.versions.joins(:dependencies).pluck(:number)
    release = package.versions.find_by!(number: 'v1.2.0')
    assert_equal 'retracted', release.status
    assert_equal Time.utc(2025), release.published_at

    versions = %w[v1.1.0 v1.2.0 v1.3.0].map { |v| { 'modulePath' => name, 'version' => v } }
    Ecosystem::Go.any_instance.stubs(:fetch_all_versions).returns(versions)
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@latest")
      .to_return(body: { Version: 'v1.3.0' }.to_json)
    @registry.sync_package(name, force: true)
    assert_equal ['github.com/google/go-cmp'], old.dependencies.pluck(:package_name)
    assert_equal %w[v1.0.0 v1.1.0 v1.2.0 v1.3.0], package.versions.joins(:dependencies).order(:number).pluck(:number)
  end

  test 'indexed releases share a short synopsis miss without skipping module checks' do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go')
    package.versions.create!(number: 'v1.0.0', registry_id: @registry.id)
    Package.any_instance.stubs(:check_status)
    synopsis = stub_request(:get, "https://pkg.go.dev/v1/package/#{name}")
      .to_return({ status: 503 }, { status: 404 }, { body: { synopsis: 'New description' }.to_json })
    versions = %w[v1.1.0 v1.2.0 v1.3.0 v1.4.0]
    versions.each_with_index do |version, index|
      package.update!(description: 'Known description') if index == 2
      manifest = stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.mod").to_return(body: "module #{name}\n")
      mod = stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true")
        .to_return(body: { path: name, version: version, commitTime: '2025-01-01T00:00:00Z' }.to_json)
      travel(index == 3 ? 6.minutes : 0.seconds) do
        SyncPackageVersionWorker.new.perform(@registry.id, name, version)
      end
      assert package.versions.exists?(number: version)
      assert_requested manifest, times: 1
      assert_requested mod, times: index + 1
      assert_equal 'Known description', package.reload.description if index == 2
      assert_requested synopsis, times: [1, 2, 2, 3][index]
    end
    assert_equal 'New description', package.reload.description
  end

  test 'an indexed release matching pkgsite latest reuses the module response' do
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go')
    package.versions.create!(number: 'v1.0.0', registry_id: @registry.id)
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/v1.1.0.mod").to_return(body: "module #{name}\n")
    latest = stub_request(:get, "https://pkg.go.dev/v1/module/#{name}?licenses=true")
      .to_return(body: { path: name, version: 'v1.1.0', deprecated: true, commitTime: '2025-01-01T00:00:00Z' }.to_json)
    stub_request(:get, "https://pkg.go.dev/v1/package/#{name}").to_return(status: 404)
    Package.any_instance.stubs(:check_status)

    SyncPackageVersionWorker.new.perform(@registry.id, name, 'v1.1.0')

    assert_requested latest, times: 1
    assert_not_requested :get, %r{/v1/versions/}
    assert_equal 'deprecated', package.versions.find_by!(number: 'v1.1.0').status
  end

  def prepare_indexed_release(version)
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go')
    package.versions.create!(number: 'v1.0.0', registry_id: @registry.id)
    proxy = "https://proxy.golang.org/cached-only/#{name}/@v/#{version}"
    stub_request(:get, "#{proxy}.mod").to_return(body: "module #{name}\n")
    Ecosystem::Go.any_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    Package.any_instance.stubs(:check_status)
    [package, "#{proxy}.info", "https://pkg.go.dev/v1/module/#{name}?version=#{version}"]
  end

  {
    'a missing tag' => { status: 404 },
    'a gone module' => { status: 410 },
    'malformed JSON' => { body: 'invalid' },
    'another module' => { path: 'example.org/other' },
    'another version' => { version: 'v1.2.0' },
    'a missing timestamp' => { commitTime: nil },
    'a malformed timestamp' => { commitTime: 'invalid' }
  }.each do |reason, response|
    test "an indexed tag uses the proxy when pkgsite returns #{reason}" do
      version = 'v1.1.0'
      package, info, url = prepare_indexed_release(version)
      metadata = { path: package.name, version: version, commitTime: '2024-01-01T00:00:00Z', retracted: true }
      stub_request(:get, info).to_return(body: { Version: version, Time: '2025-01-01T00:00:00Z' }.to_json)
      reply = response.key?(:status) || response.key?(:body) ? response : { body: metadata.merge(response).to_json }
      stub_request(:get, url).to_return(reply)
      SyncPackageVersionWorker.new.perform(@registry.id, package.name, version)

      release = package.versions.find_by!(number: version)
      assert_equal Time.utc(2025), release.published_at
      assert_nil release.status
    end
  end

  test 'pkgsite throttling on a later page defers other workers and discards the partial list' do
    @registry.save!
    name = @package.name
    package = @registry.packages.create!(name: name, ecosystem: 'Go', last_synced_at: 2.days.ago)
    last_sync = package.reload.last_synced_at
    base = "https://pkg.go.dev/v1"
    metadata = stub_request(:get, "#{base}/module/#{name}?licenses=true")
      .to_return(body: { path: name, version: 'v1.1.0' }.to_json)
    stub_request(:get, "#{base}/package/#{name}").to_return(status: 404)
    proxy = "https://proxy.golang.org/cached-only/#{name}/@v"
    stub_request(:get, "#{proxy}/v1.1.0.mod").to_return(body: "module #{name}\n")
    first = { modulePath: name, version: 'v1.1.0', commitTime: '2025-01-01T00:00:00Z' }
    stub_request(:get, "#{base}/versions/#{name}?limit=1000")
      .to_return(body: { items: [first], nextPageToken: 'next' }.to_json)
    stub_request(:get, "#{base}/versions/#{name}?limit=1000&token=next")
      .to_return(status: 429, headers: { 'Retry-After' => '300' })

    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageWorker.new.perform(@registry.id, name, true) }
    assert_in_delta 300, error.delay, 2
    assert_equal last_sync, package.reload.last_synced_at
    assert_empty package.versions
    assert_raises(Ecosystem::Base::RateLimited) { UpdateVersionsWorker.new.perform(package.id) }
    assert_raises(Ecosystem::Base::RateLimited) { CheckPackageStatusWorker.new.perform(@registry.id, package.id) }
    assert_nil package.reload.last_status_checked_at
    assert_requested metadata, times: 1

    stub_request(:get, "#{proxy}/v1.1.0.info").to_return(body: { Version: 'v1.1.0' }.to_json)
    assert_equal 'v1.1.0', @ecosystem.get_version(name, 'v1.1.0')['Version']
  ensure
    REDIS.del(Ecosystem::Go::PKGSITE_COOLDOWN)
  end

  test 'transient pkgsite failures retry without falling back to the proxy' do
    version = 'v1.1.0'
    package, info, url = prepare_indexed_release(version)
    stub_request(:get, url).to_return({ status: 429 }, { status: 408 }, { status: 503 },
      { body: { path: package.name, version: version, commitTime: '2025-01-01T00:00:00Z', retracted: true }.to_json })

    error = assert_raises(Ecosystem::Base::RateLimited) { SyncPackageVersionWorker.new.perform(@registry.id, package.name, version) }
    assert_operator SyncPackageVersionWorker.sidekiq_retry_in_block.call(0, error), :>=, error.delay
    refute package.versions.exists?(number: version)
    REDIS.del(Ecosystem::Go::PKGSITE_COOLDOWN)
    [408, 503].each do |status|
      failure = assert_raises(Ecosystem::Go::PkgsiteUnavailable) { SyncPackageVersionWorker.new.perform(@registry.id, package.name, version) }
      assert_includes failure.message, status.to_s
      refute package.versions.exists?(number: version)
    end
    SyncPackageVersionWorker.new.perform(@registry.id, package.name, version)
    assert_equal 'retracted', package.versions.find_by!(number: version).status
    assert_not_requested :get, info
  ensure
    REDIS.del(Ecosystem::Go::PKGSITE_COOLDOWN)
  end

  test 'Sidekiq reports a persistent pkgsite failure only after exhausting retries' do
    version = 'v1.1.0'
    package, _, url = prepare_indexed_release(version)
    stub_request(:get, url).to_return(status: 500)
    config = Sidekiq::Config.new(death_handlers: [])
    Sidekiq.stubs(:configure_server).yields(config)
    load Rails.root.join('config/initializers/packagist_error_reporting.rb')
    retryer = Sidekiq::JobRetry.new(config)
    worker = SyncPackageVersionWorker.new
    job = { 'class' => worker.class.name, 'args' => [@registry.id, package.name, version],
            'jid' => SecureRandom.hex(12), 'retry' => 1, 'queue' => 'versions' }
    Appsignal.expects(:send_error).never
    assert_raises(Sidekiq::JobRetry::Handled) do
      retryer.local(worker, job.to_json, 'versions') { worker.perform(*job['args']) }
    end
    retry_job = Sidekiq::RetrySet.new.find_job(job['jid'])
    assert_equal 'Ecosystem::Go::PkgsiteUnavailable', retry_job['error_class']
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    assert_includes ignored, retry_job['error_class']
    assert_not_includes ignored, PackagistErrorReporting::RetriesExhausted.name

    Appsignal.expects(:send_error).with do |error|
      error.is_a?(PackagistErrorReporting::RetriesExhausted) && error.message.include?("#{package.name}@#{version}")
    end
    assert_raises(Sidekiq::JobRetry::Handled) do
      retryer.local(worker, retry_job.item.to_json, 'versions') { worker.perform(*job['args']) }
    end
    assert Sidekiq::DeadSet.new.find_job(job['jid'])
    refute package.versions.exists?(number: version)
  ensure
    Sidekiq::RetrySet.new.find_job(job['jid'])&.delete if job
    Sidekiq::DeadSet.new.find_job(job['jid'])&.delete if job
  end

  test 'an indexed pseudo-version missing from pkgsite uses the exact proxy timestamp' do
    version = 'v1.0.1-0.20250101000000-abcdef012345'
    package, info, url = prepare_indexed_release(version)
    name = package.name
    stub_request(:get, url).to_return(status: 404)
    stub_request(:get, info).to_return(
      { status: 503 },
      { body: { Version: 'v1.2.0', Time: '2025-01-01T00:00:00Z' }.to_json },
      { body: { Version: version, Time: 'invalid' }.to_json },
      { body: { Version: version, Time: '2025-01-01T00:00:00Z' }.to_json }
    )

    3.times do
      assert_raises(RuntimeError) { SyncPackageVersionWorker.new.perform(@registry.id, name, version) }
      refute package.versions.exists?(number: version)
    end
    SyncPackageVersionWorker.new.perform(@registry.id, name, version)

    assert_equal Time.utc(2025), package.versions.find_by!(number: version).published_at
    assert_not_requested :get, %r{/v1/versions/}
  end

  test 'a full sync imports dependencies only for releases that declare the expected module' do
    @registry.save!
    name = @package.name
    proxy = "https://proxy.golang.org/cached-only/#{name}"
    @registry.ecosystem_instance.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    @registry.ecosystem_instance.stubs(:fetch_all_versions).returns(
      %w[v1.0.0 v1.1.0 v1.9.0].map { |v| { 'modulePath' => name, 'version' => v } }
    )
    stub_request(:get, "#{proxy}/@latest").to_return(body: { Version: 'v1.9.0' }.to_json)
    latest = stub_request(:get, "#{proxy}/@v/v1.9.0.mod").to_return(body: file_fixture('go/v1.9.0.mod'))
    stub_request(:get, "#{proxy}/@v/v1.0.0.mod").to_return(body: "module example.org/old\nrequire example.org/one v1.0.0\n")
    stub_request(:get, "#{proxy}/@v/v1.1.0.mod").to_return(status: 503)
    Package.any_instance.stubs(:check_status)

    package = @registry.sync_package(name, force: true)

    assert_equal ['v1.9.0'], package.versions.pluck(:number)
    assert_equal ['github.com/google/go-cmp'], package.versions.find_by!(number: 'v1.9.0').dependencies.pluck(:package_name)
    assert_requested latest, times: 1
  end

  test 'the indexed manifest is scoped to both the module path and version' do
    name = @package.name
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/v1.9.0.mod")
      .to_return(body: file_fixture('go/v1.9.0.mod'))
    @ecosystem.stubs(:fetch_package_metadata_from_pkgsite).returns(nil)
    @ecosystem.package_metadata(name, version: 'v1.9.0')

    [[name, 'v1.8.0'], ['example.com/other', 'v1.9.0']].each do |path, version|
      url = "https://proxy.golang.org/cached-only/#{path}/@v/#{version}.mod"
      stub_request(:get, url).to_return(body: "module #{path}\n")
      assert_empty @ecosystem.dependencies_metadata(path, version, nil)
      assert_requested(:get, url, times: 1)
    end
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.9.0.mod")
      .to_return({ status: 200, body: file_fixture('go/v1.9.0.mod') })
    dependencies_metadata = @ecosystem.dependencies_metadata('github.com/aws/smithy-go', 'v1.9.0', nil)

    assert_equal dependencies_metadata, [{:package_name=>"github.com/google/go-cmp", :requirements=>"v0.5.4", :kind=>"runtime", :ecosystem=>"go"}]
  end

  test 'dependencies_metadata escapes uppercase version characters for the proxy' do
    version = 'v1.0.0-RC1'
    stub_request(:get, 'https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.0.0-!r!c1.mod')
      .to_return(status: 200, body: file_fixture('go/v1.9.0.mod'))

    dependencies = @ecosystem.dependencies_metadata('github.com/aws/smithy-go', version, nil)

    assert_equal 'github.com/google/go-cmp', dependencies.first[:package_name]
  end

  test 'versions_metadata falls back to proxy when API misses' do
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.9.0.mod")
      .to_return(body: file_fixture('go/v1.9.0.mod'))
    stub_request(:get, "https://pkg.go.dev/v1/versions/github.com/aws/smithy-go?limit=1000")
      .to_return({ status: 404, body: '{"code":404,"message":"not found"}' })
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/list")
      .to_return({ status: 200, body: file_fixture('go/list') })
    stub_request(:get, "https://proxy.golang.org/cached-only/github.com/aws/smithy-go/@v/v1.9.0.info")
      .to_return({ status: 200, body: file_fixture('go/v1.9.0.info') })

    versions_metadata = @ecosystem.versions_metadata({ name: 'github.com/aws/smithy-go' })

    assert_equal versions_metadata, [{ number: "v1.9.0", published_at: "2021-11-05T22:57:36Z", status: nil }]
  end

  test 'versions_metadata includes an indexed pseudo-version omitted from the version list' do
    name = 'example.com/pseudo-only'
    version = 'v0.0.0-20260810161643-097856497a66'
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.mod").to_return(body: "module #{name}\n")
    stub_request(:get, "https://pkg.go.dev/v1/versions/#{name}?limit=1000")
      .to_return(status: 404, body: '{"code":404,"message":"not found"}')
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/list")
      .to_return(status: 200, body: '')
    stub_request(:get, "https://proxy.golang.org/cached-only/#{name}/@v/#{version}.info")
      .to_return(status: 200, body: Oj.dump('Version' => version, 'Time' => '2026-08-10T16:16:43Z'))

    versions_metadata = @ecosystem.versions_metadata({ name: name, version: version })

    assert_equal [{ number: version, published_at: '2026-08-10T16:16:43Z', status: nil }], versions_metadata
  end
end
