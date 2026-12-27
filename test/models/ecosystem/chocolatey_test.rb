require "test_helper"

class ChocolateyTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'community.chocolatey.org', url: 'https://community.chocolatey.org', ecosystem: 'chocolatey')
    @ecosystem = Ecosystem::Chocolatey.new(@registry)
    @package = Package.new(ecosystem: 'chocolatey', name: 'git', metadata: { 'docs_url' => 'https://git-scm.com/doc' })
    @version = @package.versions.build(number: '2.54.0')
  end

  test 'registry_url' do
    assert_equal 'https://community.chocolatey.org/packages/git', @ecosystem.registry_url(@package)
    assert_equal 'https://community.chocolatey.org/packages/git/2.54.0', @ecosystem.registry_url(@package, @version)
  end

  test 'download_url' do
    assert_equal 'https://community.chocolatey.org/api/v2/package/git/2.54.0', @ecosystem.download_url(@package, @version)
    assert_nil @ecosystem.download_url(@package, nil)
  end

  test 'install_command' do
    assert_equal 'choco install git', @ecosystem.install_command(@package)
    assert_equal 'choco install git --version=2.54.0', @ecosystem.install_command(@package, @version)
  end

  test 'documentation_url' do
    assert_equal 'https://git-scm.com/doc', @ecosystem.documentation_url(@package)
  end

  test 'purl' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal 'pkg:chocolatey/git@2.54.0', purl
    assert Purl.parse(purl)
  end

  test 'all_package_names follows next links' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/Packages()?$filter=IsLatestVersion%20or%20IsAbsoluteLatestVersion&$select=Id")
      .to_return({ status: 200, body: file_fixture('chocolatey/packages_page1.xml') })
    stub_request(:get, "https://community.chocolatey.org/api/v2/Packages()?$filter=IsLatestVersion%20or%20IsAbsoluteLatestVersion&$select=Id&$skiptoken='1','jq'")
      .to_return({ status: 200, body: file_fixture('chocolatey/packages_page2.xml') })
    names = @ecosystem.all_package_names
    assert_equal %w[0ad jq zoom], names
  end

  test 'full sync queues every name across multiple rate limit windows' do
    @registry.rate_limit = 0.5
    @registry.save!
    names = 451.times.map { |i| "package-#{i}" }
    @registry.stubs(:all_package_names).returns(names)
    freeze_time do
      @registry.sync_all_packages_async
      jobs = SyncPackageWorker.jobs.select { |job| job['args'].first == @registry.id }
      assert_equal names.size, jobs.size
      assert_equal names.sort, jobs.map { |job| job['args'].last }.sort
      assert_equal 30, jobs.count { |job| (job['at'] || 0) <= Time.current.to_f }
    end
  end

  test 'full sync spaces jobs when the rate allows less than one package per minute' do
    @registry.update!(rate_limit: 0.01)
    @registry.stubs(:all_package_names).returns(%w[git jq])
    freeze_time do
      @registry.sync_all_packages_async
      jobs = SyncPackageWorker.jobs.select { |job| job['args'].first == @registry.id }
      assert_equal 2, jobs.size
      assert_equal 100.seconds.from_now.to_f, jobs.last['at']
    end
  end

  test 'all_package_names returns partial results on error' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/Packages()?$filter=IsLatestVersion%20or%20IsAbsoluteLatestVersion&$select=Id")
      .to_return({ status: 200, body: file_fixture('chocolatey/packages_page1.xml') })
    stub_request(:get, "https://community.chocolatey.org/api/v2/Packages()?$filter=IsLatestVersion%20or%20IsAbsoluteLatestVersion&$select=Id&$skiptoken='1','jq'")
      .to_raise(Faraday::ConnectionFailed.new('boom'))
    names = @ecosystem.all_package_names
    assert_equal %w[0ad jq], names
    assert @ecosystem.incomplete_index
  end

  test 'repeated pagination links stop discovery and flag an incomplete index' do
    stub_request(:get, %r{\Ahttps://community\.chocolatey\.org/api/v2/Packages})
      .to_return(body: file_fixture('chocolatey/packages_page1.xml'))
    assert_equal %w[0ad jq], @registry.all_package_names
    assert @registry.ecosystem_instance.incomplete_index
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://feeds.feedburner.com/chocolatey")
      .to_return({ status: 200, body: file_fixture('chocolatey/feed.xml') })
    assert_equal %w[wwphone foldersizes jq], @ecosystem.recently_updated_package_names
  end

  test 'the RSS feed returns normalized package names without version or query strings' do
    stub_request(:get, 'https://feeds.feedburner.com/chocolatey')
      .to_return(body: '<rss><channel><item><link>https://community.chocolatey.org/packages/AdobeAIR/51.5?source=rss</link></item></channel></rss>')
    assert_equal ['adobeair'], @registry.recently_updated_package_names
  end

  test 'package_metadata' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_git.xml') })
    pkg = @ecosystem.package_metadata('git')

    assert_equal 'git', pkg[:name]
    assert_equal 'Git is a distributed version control system.', pkg[:description]
    assert_equal 'https://git-for-windows.github.io/', pkg[:homepage]
    assert_equal 'https://github.com/git-for-windows/git', pkg[:repository_url]
    assert_equal %w[git vcs], pkg[:keywords_array]
    assert_equal 'http://www.gnu.org/licenses/old-licenses/gpl-2.0.html', pkg[:metadata][:license_url]
    assert_equal 35821940, pkg[:downloads]
    assert_equal 'total', pkg[:downloads_period]
    assert_equal 'The Git Development Community', pkg[:metadata][:authors]
    assert_equal 'Git', pkg[:metadata][:title]
    assert_equal 'https://git-scm.com/doc', pkg[:metadata][:docs_url]
    assert_equal 'https://github.com/chocolatey-community/chocolatey-packages/tree/master/automatic/git', pkg[:metadata][:package_source_url]
    assert pkg[:metadata][:is_approved]
  end

  test 'package_metadata from real jq fixture' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='jq'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_jq.xml') })
    stub_request(:get, %r{\Ahttps?://community\.chocolatey\.org/api/v2/FindPackagesById.*skiptoken})
      .to_return({ status: 200, body: file_fixture('chocolatey/find_empty.xml') })
    pkg = @ecosystem.package_metadata('jq')

    assert_equal 'jq', pkg[:name]
    assert_equal 11, pkg[:releases].length
    assert_includes pkg[:keywords_array], 'json'
    assert pkg[:downloads] > 1_000_000
  end

  test 'package_metadata returns false when not found' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='nope'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_empty.xml') })
    assert_equal false, @ecosystem.package_metadata('nope')
  end

  test 'sync worker imports mixed-case IDs and four-part releases with dependencies' do
    @registry.save!
    body = file_fixture('chocolatey/find_git.xml').read.gsub('2.54.0', '2.54.0.1').gsub('2.53.0', '2.54.0')
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='Git'").to_return(body: body)
    stub_request(:get, @ecosystem.check_status_url(@package)).to_return(body: body)
    SyncPackageWorker.new.perform(@registry.id, 'Git')

    package = @registry.packages.find_by!(name: 'git')
    assert_equal 2, package.versions.count
    latest = package.latest_version
    assert_equal '2.54.0.1', latest.number
    assert_equal '[2.54.0.1]', latest.dependencies.find_by!(package_name: 'git.install').requirements
    assert_equal latest, PurlVersionLookup.new('pkg:chocolatey/Git@2.54.0.1').call.version
  end

  test 'unlisted releases do not override the listed project source' do
    body = file_fixture('chocolatey/find_git.xml').read.sub('>Approved<', '>Unlisted<')
      .sub('https://github.com/git-for-windows/git', 'https://github.com/example/obsolete')
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'").to_return(body: body)
    assert_equal 'https://github.com/git-for-windows/git', @ecosystem.package_metadata('git')[:repository_url]
  end

  test 'the worker retries failed continuation pages without importing partial history' do
    @registry.save!
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='jq'")
      .to_return(body: file_fixture('chocolatey/find_jq.xml'))
    stub_request(:get, %r{\Ahttps://community\.chocolatey\.org/api/v2/FindPackagesById.*skiptoken})
      .to_return(status: 429)
    assert_raises(Faraday::Error) { SyncPackageWorker.new.perform(@registry.id, 'jq') }
    assert_empty @registry.packages
  end

  test 'a failed status check does not mark the package removed' do
    stub_request(:get, @ecosystem.check_status_url(@package)).to_return(status: 503, body: '<html>Unavailable</html>')
    assert_equal false, @ecosystem.check_status(@package)
  end

  test 'versions_metadata' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_git.xml') })
    pkg = @ecosystem.package_metadata('git')
    versions = @ecosystem.versions_metadata(pkg)

    assert_equal 2, versions.length
    v = versions.find { |x| x[:number] == '2.54.0' }
    assert_equal '2026-04-01T10:00:00.000', v[:published_at]
    assert_equal 'sha512-ZmFrZWhhc2g=', v[:integrity]
    assert_equal 412055, v[:metadata][:downloads]
    assert_equal 5196, v[:metadata][:package_size]
    refute v[:metadata][:is_prerelease]
    assert_equal 'git.install:[2.54.0]:|chocolatey-core.extension:1.3.3:', v[:metadata][:dependencies]
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_git.xml') })
    pkg = @ecosystem.package_metadata('git')
    deps = @ecosystem.dependencies_metadata('git', '2.54.0', pkg)

    assert_equal 2, deps.length
    install = deps.find { |d| d[:package_name] == 'git.install' }
    assert_equal '[2.54.0]', install[:requirements]
    assert_equal 'runtime', install[:kind]
    assert_equal 'chocolatey', install[:ecosystem]
    ext = deps.find { |d| d[:package_name] == 'chocolatey-core.extension' }
    assert_equal '1.3.3', ext[:requirements]
  end

  test 'dependencies_metadata for version without entry' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_git.xml') })
    pkg = @ecosystem.package_metadata('git')
    assert_equal [], @ecosystem.dependencies_metadata('git', '0.0.1', pkg)
  end

  test 'parse_dependencies handles empty and blank' do
    assert_equal [], @ecosystem.parse_dependencies(nil)
    assert_equal [], @ecosystem.parse_dependencies('')
  end

  test 'parse_dependencies handles missing range' do
    deps = @ecosystem.parse_dependencies('foo::|bar:1.0:net45')
    assert_equal 'foo', deps[0][:package_name]
    assert_equal '*', deps[0][:requirements]
    assert_equal 'bar', deps[1][:package_name]
    assert_equal '1.0', deps[1][:requirements]
  end

  test 'check_status removed when no entries' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='gone'&$top=1")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_empty.xml') })
    assert_equal 'removed', @ecosystem.check_status(Package.new(name: 'gone'))
  end

  test 'check_status nil when entries present' do
    stub_request(:get, "https://community.chocolatey.org/api/v2/FindPackagesById()?id='git'&$top=1")
      .to_return({ status: 200, body: file_fixture('chocolatey/find_git.xml') })
    assert_nil @ecosystem.check_status(Package.new(name: 'git'))
  end

  test 'has_dependent_repos' do
    refute @ecosystem.has_dependent_repos?
  end
end
