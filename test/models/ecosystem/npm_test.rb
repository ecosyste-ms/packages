require "test_helper"

class NpmTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    @ecosystem = Ecosystem::Npm.new(@registry)
    @package = Package.new(ecosystem: 'npm', name: 'base62')
    @version = @package.versions.build(number: '2.0.1')
    @maintainer = @registry.maintainers.build(login: 'foo')
  end

  test 'a stalled download request returns control to the job after one attempt' do
    request = stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/base62').to_timeout
    assert_raises(Faraday::TimeoutError) { @ecosystem.fetch_download_counts(['base62']) }
    assert_requested request, times: 1
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://www.npmjs.com/package/base62'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://www.npmjs.com/package/base62/v/2.0.1'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, "https://registry.npmjs.org/base62/-/base62-2.0.1.tgz"
  end

  test 'download_url for namespaced packages' do
    @package.name = '@digital-boss/n8n-nodes-mollie'
    download_url = @ecosystem.download_url(@package, '0.2.0')
    assert_equal download_url, "https://registry.npmjs.org/@digital-boss/n8n-nodes-mollie/-/n8n-nodes-mollie-0.2.0.tgz"
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_nil documentation_url
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_nil documentation_url
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'npm install base62'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'npm install base62@2.0.1'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://registry.npmjs.org/base62"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:npm/base62'
    assert Purl.parse(purl)
  end

  test 'purl with namespace' do
    @package = Package.new(ecosystem: 'npm', name: '@fudge-ai/browser', namespace: 'fudge-ai')
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:npm/%40fudge-ai/browser'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:npm/base62@2.0.1'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://raw.githubusercontent.com/nice-registry/all-the-package-names/master/names.json")
      .to_return({ status: 200, body: file_fixture('npm/names.json') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 290
    assert_equal all_package_names.last, '03-creatfront'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://npm.ecosyste.ms/recent")
      .to_return({ status: 200, body: file_fixture('npm/recent') })
    stub_request(:get, "https://registry.npmjs.org/-/rss?descending=true&limit=50")
      .to_return({ status: 200, body: file_fixture('npm/new-rss') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 250
    assert_equal recently_updated_package_names.last, 'test-raydium-sdk-v2'
  end

  test 'syncing a name that cannot form a registry URL finds no package' do
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    ['`8.43.0`', 'on-headers, verdaccio'].each do |name|
      assert_equal false, SyncPackageWorker.new.perform(registry.id, name)
    end
    assert_equal 0, registry.packages.count
  end

  test 'sync checks deprecation using the metadata it imported' do
    registry = Registry.create!(name: 'npmjs.org', url: 'https://registry.npmjs.org', ecosystem: 'npm')
    body = JSON.parse(file_fixture('npm/base62').read)
    body['versions'].each_value { |version| version['deprecated'] = 'Use another package' }
    request = stub_request(:get, 'https://registry.npmjs.org/base62').to_return(body: body.to_json)

    SyncPackageWorker.new.perform(registry.id, 'base62')

    assert_equal 'deprecated', registry.packages.find_by!(name: 'base62').status
    assert_requested request, times: 1
  end

  test 'package_metadata' do
    stub_request(:get, "https://registry.npmjs.org/base62")
      .to_return({ status: 200, body: file_fixture('npm/base62') })
    package_metadata = @ecosystem.package_metadata('base62')

    assert_equal package_metadata[:name], "base62"
    assert_equal package_metadata[:description], "JavaScript Base62 encode/decoder"
    assert_equal package_metadata[:homepage], "https://github.com/base62/base62.js"
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal package_metadata[:repository_url], "https://github.com/base62/base62.js"
    assert_equal package_metadata[:keywords_array], ["base-62", "encoder", "decoder"]
    assert_nil package_metadata[:downloads]
    assert_equal package_metadata[:downloads_period], "last-month"
    assert_not_requested :get, "https://api.npmjs.org/downloads/point/last-month/base62"
    assert_nil package_metadata[:namespace]
    assert_equal package_metadata[:metadata], {"funding"=>nil, "dist-tags"=>{"latest"=>"2.0.1"}, "contentPolicy"=>nil, "repository"=>{"type"=>"git", "url"=>"git+https://github.com/base62/base62.js.git"}}
  end

  test 'versions_metadata' do
    stub_request(:get, "https://registry.npmjs.org/base62")
      .to_return({ status: 200, body: file_fixture('npm/base62') })
    package_metadata = @ecosystem.package_metadata('base62')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata.length, 16
    
    first_version = versions_metadata.find { |v| v[:number] == "0.1.0" }
    assert_equal first_version[:number], "0.1.0"
    assert_equal first_version[:published_at], "2012-02-24T18:04:06.916Z"
    assert_equal first_version[:licenses], ""
    assert_equal first_version[:integrity], "sha1-03b8bde71477f095dff3455ccd5f8e0fd6bf91fa"
    assert_nil first_version[:metadata][:deprecated]
    assert_equal first_version[:metadata]["_npmUser"], {"name"=>"andrewnez", "email"=>"andrewnez@gmail.com"}
    assert_equal first_version[:metadata]["engines"], {"node"=>"*"}
    assert_nil first_version[:metadata]["exports"]
    assert_nil first_version[:metadata]["browserify"]
    assert_equal({"type"=>"git", "url"=>"git://github.com/andrew/base62.js.git"}, first_version[:metadata]["repository"])
  
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://registry.npmjs.org/base62")
      .to_return({ status: 200, body: file_fixture('npm/base62') })
    package_metadata = @ecosystem.package_metadata('base62')
    dependencies_metadata = @ecosystem.dependencies_metadata('base62', '2.0.0', package_metadata)

    assert_equal dependencies_metadata, [
      {:package_name=>"mocha", :requirements=>"~5.1.0", :kind=>"Development", :optional=>false, :ecosystem=>"npm"}
    ]
  end

  test 'maintainer_url' do
    assert_equal @ecosystem.maintainer_url(@maintainer), 'https://www.npmjs.com/~foo'
  end

  test 'fetch_download_counts bulk-fetches unscoped names' do
    stub_request(:get, "https://api.npmjs.org/downloads/point/last-month/base62,express")
      .to_return(status: 200, body: '{"base62":{"downloads":10},"express":{"downloads":20}}', headers: { 'Content-Type' => 'application/json' })
    counts = @ecosystem.fetch_download_counts(['base62', 'express'])
    assert_equal({ 'base62' => 10, 'express' => 20 }, counts)
  end

  test 'check_status uses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://registry.npmjs.org/base62")
      .to_return({ status: 200, body: file_fixture('npm/base62') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('base62')

    # check_status should reuse cached data, not make a new request
    status = @ecosystem.check_status(@package)
    assert_nil status # base62 is not deprecated/removed

    # The registry URL should only have been called once (for the initial fetch)
    assert_requested(:get, "https://registry.npmjs.org/base62", times: 1)
  end

  test 'versions_metadata includes npm specific fields for modern packages' do
    stub_request(:get, "https://registry.npmjs.org/react")
      .to_return({ status: 200, body: file_fixture('npm/react_fresh') })
    package_metadata = @ecosystem.package_metadata('react')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    assert_equal first_version[:metadata]["engines"], {"node" => ">=0.10.0"}
    assert_equal first_version[:metadata]["_nodeVersion"], "18.20.0"
    assert_equal first_version[:metadata]["_npmVersion"], "10.5.0"
    assert_equal first_version[:metadata]["exports"]["."]["default"], "./index.js"
    assert_equal first_version[:metadata]["browserify"]["transform"], ["loose-envify"]
    assert_equal first_version[:metadata]["contentPolicy"], {"class"=>"dual-use"}
    assert_equal package_metadata[:metadata]["contentPolicy"], {"class"=>"dual-use"}
  end

  test 'repository_url with string repository in latest version' do
    url = @ecosystem.repository_url({}, { "repository" => "https://github.com/foo/bar" })
    assert_equal "https://github.com/foo/bar", url
  end

  test 'repository_url expands github shorthand in latest version' do
    url = @ecosystem.repository_url({}, { "repository" => { "type" => "git", "url" => "github:foo/bar" } })
    assert_equal "https://github.com/foo/bar", url
  end

  test 'repository_url expands bare owner/repo shorthand in latest version' do
    url = @ecosystem.repository_url({}, { "repository" => "foo/bar" })
    assert_equal "https://github.com/foo/bar", url
  end

  test 'repository_url falls back to package level repository' do
    package = { "repository" => { "type" => "git", "url" => "https://github.com/foo/package" } }
    url = @ecosystem.repository_url(package, {})
    assert_equal "https://github.com/foo/package", url
  end

  test 'repository_url unwraps repository arrays' do
    url = @ecosystem.repository_url({}, { "repository" => [{ "type" => "git", "url" => "https://github.com/foo/arr" }] })
    assert_equal "https://github.com/foo/arr", url
  end

  test 'repository_url keeps placeholder exclusions' do
    package = { "repository" => "npm/security-holder" }
    url = @ecosystem.repository_url(package, {})
    assert_nil url
  end

  test 'a malformed release repository URL falls back to the package repository' do
    source = JSON.parse(file_fixture("npm/repository-package-fallback.json").read)
    source['time'] = {}
    source['versions']['1.0.0']['repository'] = { 'url' => { 'type' => 'git' } }
    stub_request(:get, 'https://registry.npmjs.org/fixture-repo').to_return(body: source.to_json)
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/fixture-repo')
      .to_return(body: '{"downloads":1}')

    metadata = @ecosystem.package_metadata('fixture-repo')
    assert_equal 'https://github.com/foo/package', metadata[:repository_url]
  end

  test 'repository metadata imports string, object, shorthand, fallback, array and placeholder forms' do
    {
      'string-version' => 'https://github.com/date-fns/date-fns',
      'github-object' => 'https://github.com/moment/moment',
      'bare-string' => 'https://github.com/foo/bar',
      'package-fallback' => 'https://github.com/foo/package',
      'array' => 'https://github.com/foo/arr',
      'placeholder' => nil
    }.each do |fixture, expected|
      source = JSON.parse(file_fixture("npm/repository-#{fixture}.json").read)
      source['time'] = {}
      stub_request(:get, 'https://registry.npmjs.org/fixture-repo')
        .to_return(status: 200, body: source.to_json)
      stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/fixture-repo')
        .to_return(status: 200, body: '{"downloads":1}')
      @ecosystem = Ecosystem::Npm.new(@registry)
      metadata = @ecosystem.package_metadata('fixture-repo')
      actual = metadata[:repository_url]
      if expected.nil?
        assert_nil actual, fixture
      else
        assert_equal expected, actual, fixture
      end
      declared = source['versions']['1.0.0']['repository']
      assert_equal declared || source['repository'], metadata[:metadata]['repository'], fixture
      version_repository = @ecosystem.versions_metadata(metadata).first[:metadata]['repository']
      if declared.nil?
        assert_nil version_repository, fixture
      else
        assert_equal declared, version_repository, fixture
      end
    end
  end

  test 'package repository falls back when version declaration has no URL' do
    source = JSON.parse(file_fixture('npm/repository-package-fallback.json').read)
    source['time'] = {}
    source['versions']['1.0.0']['repository'] = { 'directory' => 'packages/core' }
    stub_request(:get, 'https://registry.npmjs.org/fixture-repo')
      .to_return(status: 200, body: source.to_json)
    stub_request(:get, 'https://api.npmjs.org/downloads/point/last-month/fixture-repo')
      .to_return(status: 200, body: '{"downloads":1}')

    metadata = @ecosystem.package_metadata('fixture-repo')

    assert_equal 'https://github.com/foo/package', metadata[:repository_url]
    assert_equal 'github:foo/package', metadata[:metadata]['repository']
    assert_equal({ 'directory' => 'packages/core' }, @ecosystem.versions_metadata(metadata).first[:metadata]['repository'])
  end

end
