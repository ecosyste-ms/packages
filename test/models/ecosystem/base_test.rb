require "test_helper"

class BaseTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create(name: 'Test Registry', url: 'https://test.example.com', ecosystem: 'test')
    @ecosystem = Ecosystem::Base.new(@registry)
    @package = @registry.packages.create(ecosystem: 'test', name: 'test-package')
  end

  test 'feed_titles logs and returns an empty list when the feed fails' do
    stub_request(:get, 'https://test.example.com/feed.xml').to_timeout
    Rails.logger.expects(:warn).with(regexp_matches(%r{Failed to read feed https://test.example.com/feed.xml: Faraday::TimeoutError}))

    assert_equal [], @ecosystem.feed_titles('https://test.example.com/feed.xml')
  end

  test 'download_and_cache does not pass the url through a shell' do
    marker = Rails.root.join('tmp', "download-injection-#{SecureRandom.hex(4)}")
    cache_key = "base-test-#{SecureRandom.hex(4)}"

    assert_nil @ecosystem.download_and_cache("https://test.invalid/index;touch #{marker};#", cache_key)
    refute File.exist?(marker)
  ensure
    FileUtils.rm_f(marker)
  end

  test 'tarball_entry reads a file below the top level directory' do
    body = file_fixture('cran/AssetAllocation_0.1.0.tar.gz').read

    assert_match(/\APackage: AssetAllocation/, @ecosystem.tarball_entry(body, 'DESCRIPTION'))
    assert_nil @ecosystem.tarball_entry(body, 'MISSING')
  end

  test 'tarball_entry returns nil for an entry over the size limit' do
    contents = "Imports: Rcpp\n" * (Ecosystem::Base::MAX_TARBALL_ENTRY_SIZE / 14 + 1)
    io = StringIO.new
    Zlib::GzipWriter.wrap(io) do |gz|
      Gem::Package::TarWriter.new(gz) { |tar| tar.add_file_simple('pkg/DESCRIPTION', 0o644, contents.bytesize) { |file| file.write(contents) } }
    end

    assert_nil @ecosystem.tarball_entry(io.string, 'DESCRIPTION')
  end

  test 'check_status returns nil when URL is blank' do
    @package.update(repository_url: nil, homepage: nil)
    status = @ecosystem.check_status(@package)
    assert_nil status
  end

  test 'check_status returns false when URL is invalid' do
    # Create a package with an invalid URI in repository_url
    invalid_package = @registry.packages.create(
      ecosystem: 'test',
      name: 'invalid-uri-package',
      repository_url: 'https://MTAnalytics (#11070)'
    )

    # Mock check_status_url to return the invalid URL
    @ecosystem.stubs(:check_status_url).returns('https://MTAnalytics (#11070)')
    status = @ecosystem.check_status(invalid_package)
    assert_equal false, status
  end

  test 'check_status returns removed for 404 status' do
    stub_request(:head, "https://example.com/package")
      .to_return(status: 404)

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    status = @ecosystem.check_status(@package)
    assert_equal 'removed', status
  end

  test 'check_status returns removed for 410 status' do
    stub_request(:head, "https://example.com/package")
      .to_return(status: 410)

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    status = @ecosystem.check_status(@package)
    assert_equal 'removed', status
  end

  test 'request emits registry_http_requests metric tagged by host and status' do
    stub_request(:get, "https://registry.example.org/pkg.json")
      .to_return(status: 200, body: '{}')

    Appsignal.expects(:increment_counter).with("registry_http_requests", 1, host: "registry.example.org", status: "200")
    Appsignal.expects(:add_distribution_value).with("registry_http_duration", anything, host: "registry.example.org")

    @ecosystem.send(:get_raw, "https://registry.example.org/pkg.json")
  end

  test 'automatic API keys are scoped to HTTPS ecosyste.ms subdomains without changing caller headers' do
    previous_key = ENV['ECOSYSTEMS_API_KEY']
    ENV['ECOSYSTEMS_API_KEY'] = 'test-service-key'
    options = {headers: {'X-Trace-Id' => 'trace'}}
    urls = {
      'https://repos.ecosyste.ms/api/v1/registries' => true,
      'https://REPOS.ECOSYSTE.MS/api/v1/registries' => true,
      'https://example.com/probe.ecosyste.ms' => false,
      'https://example.com/?next=https://repos.ecosyste.ms' => false,
      'https://repos.ecosyste.ms.example.com/data' => false,
      'https://repos.ecosyste.ms@example.com/data' => false,
      'http://repos.ecosyste.ms/api/v1/registries' => false
    }
    urls.each do |url, send_key|
      stub_request(:get, url).with do |request|
        request.headers['X-Api-Key'] == (send_key ? 'test-service-key' : nil) &&
          request.headers['X-Trace-Id'] == 'trace'
      end.to_return(status: 200, body: '{}')

      assert_equal '{}', @ecosystem.send(:get_raw, url, options)
    end
    assert_equal({headers: {'X-Trace-Id' => 'trace'}}, options)
  ensure
    ENV['ECOSYSTEMS_API_KEY'] = previous_key
  end

  test 'redirects retain automatic API keys only on permitted HTTPS hosts' do
    previous_key = ENV['ECOSYSTEMS_API_KEY']
    ENV['ECOSYSTEMS_API_KEY'] = 'test-service-key'
    source = 'https://repos.ecosyste.ms/api/v1/registries'
    destinations = {
      'https://example.com/data' => false,
      'http://repos.ecosyste.ms/data' => false,
      'https://packages.ecosyste.ms/api/v1/registries' => true
    }
    destinations.each do |destination, send_key|
      stub_request(:get, source).with(headers: {'X-API-Key' => 'test-service-key'})
        .to_return(status: 302, headers: {'Location' => destination})
      stub_request(:get, destination).with do |request|
        request.headers['X-Api-Key'] == (send_key ? 'test-service-key' : nil)
      end.to_return(status: 200, body: '{}')

      assert_equal '{}', @ecosystem.send(:get_raw, source)
    end
  ensure
    ENV['ECOSYSTEMS_API_KEY'] = previous_key
  end

  test 'check_status emits registry_http_requests metric' do
    stub_request(:head, "https://example.com/package")
      .to_return(status: 404)

    Appsignal.expects(:increment_counter).with("registry_http_requests", 1, host: "example.com", status: "404")
    Appsignal.stubs(:add_distribution_value)

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    @ecosystem.check_status(@package)
  end

  test 'check_status returns nil for 200 status' do
    stub_request(:head, "https://example.com/package")
      .to_return(status: 200)

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    status = @ecosystem.check_status(@package)
    assert_nil status
  end

  test 'check_status returns false for unsuccessful status' do
    stub_request(:head, "https://example.com/package")
      .to_return(status: 500)

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    status = @ecosystem.check_status(@package)
    assert_equal false, status
  end

  test 'check_status returns false on Faraday errors so status is left untouched' do
    stub_request(:head, "https://example.com/package")
      .to_raise(Faraday::ConnectionFailed.new('Connection failed'))

    @ecosystem.stubs(:check_status_url).returns('https://example.com/package')
    status = @ecosystem.check_status(@package)
    assert_equal false, status
  end

  test 'download_and_cache returns nil on HTTP errors' do
    cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
    FileUtils.mkdir_p(cache_dir)
    cached_file = cache_dir.join('test-download-fail')
    FileUtils.rm_f(cached_file)

    stub_request(:get, 'https://nonexistent.example.com/file.tar.gz').to_return(status: 404)
    result = @ecosystem.download_and_cache('https://nonexistent.example.com/file.tar.gz', 'test-download-fail', ttl: 0.seconds)

    assert_nil result
    FileUtils.rm_f(cached_file)
  end

  test 'download_and_cache returns nil when tar extraction produces no files' do
    cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
    FileUtils.mkdir_p(cache_dir)
    cached_file = cache_dir.join('test-tar-fail')
    FileUtils.rm_f(cached_file)

    Dir.mktmpdir do |test_dir|
      empty_tar = File.join(test_dir, 'empty.tar.gz')
      `tar -czf #{empty_tar} -T /dev/null`

      test_url = 'https://test.example.com/empty.tar.gz'
      stub_request(:get, test_url).to_return(body: File.binread(empty_tar))

      result = @ecosystem.download_and_cache(test_url, 'test-tar-fail', ttl: 0.seconds)

      assert_nil result
    end

    FileUtils.rm_f(cached_file)
  end

  test 'a late download failure preserves a concurrent refresh' do
    key = "race-#{SecureRandom.hex(8)}"
    cached = Rails.root.join('tmp', 'cache', 'ecosystems', key)
    url = 'https://example.com/index'
    stub_request(:get, url).to_return do
      File.write(cached, 'fresh index')
      { status: 404 }
    end

    assert_nil @ecosystem.download_and_cache(url, key)
    assert_equal cached, @ecosystem.download_and_cache(url, key)
    assert_equal 'fresh index', cached.read
    assert_requested :get, url, times: 1
  ensure
    FileUtils.rm_f(cached)
  end

  test 'download_and_cache leaves expired files untouched and refuses to serve them' do
    cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
    FileUtils.mkdir_p(cache_dir)
    cached_file = cache_dir.join('test-stale-cache')
    File.write(cached_file, 'old stale content')
    old_time = 2.hours.ago.to_time
    File.utime(old_time, old_time, cached_file)

    stub_request(:get, 'https://nonexistent.example.com/file.tar.gz').to_return(status: 404)
    result = @ecosystem.download_and_cache('https://nonexistent.example.com/file.tar.gz', 'test-stale-cache', ttl: 0.seconds)

    assert_nil result
    assert_equal 'old stale content', cached_file.read
    assert_equal old_time.to_i, cached_file.mtime.to_i
  ensure
    FileUtils.rm_f(cached_file)
  end

  test 'parse_apkindex returns empty array when file is nil' do
    result = @ecosystem.parse_apkindex(nil)
    assert_equal [], result
  end

  test 'parse_apkindex returns empty array when file does not exist' do
    result = @ecosystem.parse_apkindex('/nonexistent/file/path')
    assert_equal [], result
  end

  test 'download_and_cache returns cached file when it exists and is fresh' do
    cache_dir = Rails.root.join('tmp', 'cache', 'ecosystems')
    FileUtils.mkdir_p(cache_dir)
    cached_file = cache_dir.join('test-cache-fresh')
    File.write(cached_file, 'test content')

    result = @ecosystem.download_and_cache('https://example.com/file.txt', 'test-cache-fresh', ttl: 1.hour)

    assert_equal cached_file, result
    assert cached_file.exist?
    FileUtils.rm_f(cached_file)
  end

  test 'sync_tag_backed_versions refreshes moved sha and published_at' do
    version = @package.versions.create(number: 'v2', published_at: 2.days.ago, metadata: { 'sha' => 'old', 'download_url' => 'old_url', 'other' => 'kept' })
    published = 1.hour.ago.change(usec: 0)

    @ecosystem.sync_tag_backed_versions(@package, [
      { number: 'v2', published_at: published, metadata: { sha: 'new', download_url: 'new_url' } }
    ])

    version.reload
    assert_equal 'new', version.metadata['sha']
    assert_equal 'new_url', version.metadata['download_url']
    assert_equal 'kept', version.metadata['other']
    assert_equal published, version.published_at
    assert_nil version.status
  end

  test 'sync_tag_backed_versions keeps existing download_url when incoming omits it' do
    version = @package.versions.create(number: 'v3', metadata: { 'sha' => 'old', 'download_url' => 'keep_me' })

    @ecosystem.sync_tag_backed_versions(@package, [
      { number: 'v3', metadata: { sha: 'new' } }
    ])

    version.reload
    assert_equal 'new', version.metadata['sha']
    assert_equal 'keep_me', version.metadata['download_url']
  end

  test 'sync_tag_backed_versions marks missing versions removed and restores returning versions' do
    gone = @package.versions.create(number: 'gone', metadata: { 'sha' => 'a' })
    already_removed = @package.versions.create(number: 'also-gone', status: 'removed', updated_at: 2.days.ago)
    already_removed_updated_at = already_removed.updated_at
    back = @package.versions.create(number: 'back', status: 'removed', metadata: { 'sha' => 'same' })

    @ecosystem.sync_tag_backed_versions(@package, [
      { 'number' => 'back', 'metadata' => { 'sha' => 'same' } },
      { 'number' => 'kept', 'metadata' => { 'sha' => 'x' } }
    ])

    assert_equal 'removed', gone.reload.status
    assert_equal 'removed', already_removed.reload.status
    assert_equal already_removed_updated_at.to_i, already_removed.updated_at.to_i
    assert_nil back.reload.status
  end

  test 'sync_tag_backed_versions leaves non-removed status alone when sha is unchanged' do
    version = @package.versions.create(number: 'v1', status: 'deprecated', metadata: { 'sha' => 'same' })

    @ecosystem.sync_tag_backed_versions(@package, [
      { number: 'v1', metadata: { sha: 'same' } }
    ])

    assert_equal 'deprecated', version.reload.status
  end

  test 'sync_tag_backed_versions does nothing when versions_metadata is empty' do
    version = @package.versions.create(number: 'v1', metadata: { 'sha' => 'a' })

    @ecosystem.sync_tag_backed_versions(@package, [])

    assert_nil version.reload.status
  end

  test 'sync_tag_backed_versions skips removal when the tags page is full' do
    beyond_page = @package.versions.create(number: 'old', metadata: { 'sha' => 'a' })
    full_page = Array.new(Ecosystem::Base::REPOS_TAGS_PER_PAGE) { |i| { number: "v#{i}", metadata: { sha: "s#{i}" } } }

    @ecosystem.sync_tag_backed_versions(@package, full_page)

    assert_nil beyond_page.reload.status
  end
end
