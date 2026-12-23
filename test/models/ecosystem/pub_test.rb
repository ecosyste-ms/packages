require "test_helper"

class PubTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Pub.dev', url: 'https://pub.dev', ecosystem: 'pub')
    @ecosystem = Ecosystem::Pub.new(@registry)
    @package = Package.new(ecosystem: 'pub', name: 'bloc')
    @version = @package.versions.build(number: '8.0.3')
    stub_request(:get, "https://pub.dev/api/packages/bloc/score")
      .to_return(body: { downloadCount30Days: 12345 }.to_json)
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://pub.dev/packages/bloc'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://pub.dev/packages/bloc/versions/8.0.3'
  end

  test 'download_url' do
    [@version, @version.number].each do |version|
      assert_equal 'https://pub.dev/api/archives/bloc-8.0.3.tar.gz', @ecosystem.download_url(@package, version)
    end
  end

  test 'download_url without a version' do
    [nil, '', ' '].each do |version|
      assert_nil @ecosystem.download_url(@package, version)
    end
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal 'https://pub.dev/documentation/bloc/latest/', documentation_url
  end

  test 'documentation_url with version' do
    [@version, @version.number].each do |version|
      assert_equal 'https://pub.dev/documentation/bloc/8.0.3/', @ecosystem.documentation_url(@package, version)
    end
  end

  test 'documentation_url with a blank version uses latest' do
    [nil, '', ' '].each do |version|
      assert_equal 'https://pub.dev/documentation/bloc/latest/', @ecosystem.documentation_url(@package, version)
    end
  end

  test 'archive and documentation URLs preserve prerelease versions' do
    version = @package.versions.build(number: '9.0.0-dev.1')

    assert_equal 'https://pub.dev/api/archives/bloc-9.0.0-dev.1.tar.gz', @ecosystem.download_url(@package, version)
    assert_equal 'https://pub.dev/documentation/bloc/9.0.0-dev.1/', @ecosystem.documentation_url(@package, version)
  end

  test 'archive and documentation URLs use the configured registry URL' do
    @registry.url = 'https://pub.example/dart'
    ecosystem = Ecosystem::Pub.new(@registry)

    assert_equal 'https://pub.example/dart/api/archives/bloc-8.0.3.tar.gz', ecosystem.download_url(@package, @version)
    assert_equal 'https://pub.example/dart/documentation/bloc/latest/', ecosystem.documentation_url(@package)
    assert_equal 'https://pub.example/dart/documentation/bloc/8.0.3/', ecosystem.documentation_url(@package, @version)
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'dart pub add bloc'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'dart pub add bloc:8.0.3'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://pub.dev/packages/bloc"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:pub/bloc'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:pub/bloc@8.0.3'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://pub.dev/api/package-names")
      .to_return({ status: 200, body: file_fixture('pub/package-names') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 35697
    assert_equal all_package_names.last, 'zzz_heelp_t'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://pub.dev/api/packages?page=1")
      .to_return({ status: 200, body: file_fixture('pub/packages?page=1') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 100
    assert_equal recently_updated_package_names.last, 'serverpod'
  end
  
  test 'package_metadata' do
    stub_request(:get, "https://pub.dev/api/packages/bloc")
      .to_return({ status: 200, body: file_fixture('pub/bloc') })
    package_metadata = @ecosystem.package_metadata('bloc')

    assert_equal package_metadata[:name], "bloc"
    assert_equal package_metadata[:description], "A predictable state management library that helps implement the BLoC (Business Logic Component) design pattern."
    assert_equal package_metadata[:homepage], "https://github.com/felangel/bloc"
    assert_nil package_metadata[:licenses]
    assert_equal package_metadata[:repository_url], "https://github.com/felangel/bloc"
    assert_nil package_metadata[:keywords_array]
    assert_equal 12345, package_metadata[:downloads]
    assert_equal 'last-month', package_metadata[:downloads_period]
  end

  test 'sync keeps the previous download count until pub.dev supplies a new one' do
    @registry.save!
    stub_request(:get, "https://pub.dev/api/packages/bloc")
      .to_return(body: file_fixture('pub/bloc'))
    stub_request(:get, "https://pub.dev/api/packages/bloc/score")
      .to_return(body: { downloadCount30Days: 42 }.to_json)
      .then.to_return(body: { downloadCount30Days: nil }.to_json)
      .then.to_return(status: 503)
      .then.to_return(body: { downloadCount30Days: 0 }.to_json)

    [42, 42, 42, 0].each do |expected|
      package = @registry.sync_package('bloc', force: true).reload
      assert_equal expected, package.downloads
      assert_equal 'last-month', package.downloads_period
    end
  end

  test 'repository_url falls back to issue_tracker' do
    pkg = {
      "name" => "foo",
      "latest" => {
        "pubspec" => {
          "homepage" => "https://foo.example.com",
          "issue_tracker" => "https://github.com/foo/bar/issues",
        },
      },
      "versions" => [],
    }
    mapped = @ecosystem.map_package_metadata(pkg)

    assert_equal "https://github.com/foo/bar", mapped[:repository_url]
  end

  test 'versions_metadata' do
    stub_request(:get, "https://pub.dev/api/packages/bloc")
      .to_return({ status: 200, body: file_fixture('pub/bloc') })
    package_metadata = @ecosystem.package_metadata('bloc')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata.first, {:number=>"0.1.0", :published_at=>"2018-10-08T02:30:26.298213Z", :integrity=>nil}
    assert_equal versions_metadata.last, {:number=>"8.0.3", :published_at=>"2022-02-28T16:43:11.890583Z", :integrity=>nil}
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://pub.dev/api/packages/bloc")
      .to_return({ status: 200, body: file_fixture('pub/bloc') })
    package_metadata = @ecosystem.package_metadata('bloc')
    dependencies_metadata = @ecosystem.dependencies_metadata('bloc', '8.0.3', package_metadata)
    
    assert_equal dependencies_metadata, [
      {:package_name=>"meta", :requirements=>"^1.3.0", :kind=>"runtime", :optional=>false, :ecosystem=>"pub"},
      {:package_name=>"mocktail", :requirements=>"^0.2.0", :kind=>"Development", :optional=>false, :ecosystem=>"pub"},
      {:package_name=>"stream_transform", :requirements=>"^2.0.0", :kind=>"Development", :optional=>false, :ecosystem=>"pub"},
      {:package_name=>"test", :requirements=>"^1.18.2", :kind=>"Development", :optional=>false, :ecosystem=>"pub"}
    ]
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://pub.dev/api/packages/bloc")
      .to_return({ status: 200, body: file_fixture('pub/bloc') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('bloc')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The API should only have been called once (for the initial fetch)
    assert_requested(:get, "https://pub.dev/api/packages/bloc", times: 1)
    # The registry URL should NOT have been hit
    assert_not_requested(:get, "https://pub.dev/packages/bloc")
    assert_not_requested(:head, "https://pub.dev/packages/bloc")
  end

  test 'check_status returns discontinued when isDiscontinued is set' do
    @ecosystem.stubs(:fetch_package_metadata).with('bloc').returns({ 'name' => 'bloc', 'isDiscontinued' => true })
    assert_equal 'discontinued', @ecosystem.check_status(@package)
  end

  test 'check_status returns nil when isDiscontinued is false' do
    @ecosystem.stubs(:fetch_package_metadata).with('bloc').returns({ 'name' => 'bloc', 'isDiscontinued' => false })
    assert_nil @ecosystem.check_status(@package)
  end

  test 'check_status returns false when the request errors' do
    @ecosystem.stubs(:fetch_package_metadata).with('bloc').returns(nil)
    stub_request(:get, "https://pub.dev/packages/bloc").to_raise(Faraday::ConnectionFailed.new('boom'))
    assert_equal false, @ecosystem.check_status(@package)
  end

  test 'check_status returns false when the metadata request errors but the package page exists' do
    stub_request(:get, "https://pub.dev/api/packages/bloc").to_raise(Faraday::ConnectionFailed.new('boom'))
    stub_request(:get, "https://pub.dev/packages/bloc").to_return(status: 200)
    assert_equal false, @ecosystem.check_status(@package)
  end

  test 'check_status returns false when the package page request is unsuccessful' do
    @ecosystem.stubs(:fetch_package_metadata).with('bloc').returns(nil)
    stub_request(:get, "https://pub.dev/packages/bloc").to_return(status: 500)
    assert_equal false, @ecosystem.check_status(@package)
  end
end
