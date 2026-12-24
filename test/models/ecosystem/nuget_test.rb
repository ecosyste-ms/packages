require "test_helper"

class NugetTest < ActiveSupport::TestCase
  setup do
    stub_request(:get, %r{\Ahttps://api\.nuget\.org/v3/catalog0/}).to_return(status: 200, body: '{}')
    @registry = Registry.new(default: true, name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    @ecosystem = Ecosystem::Nuget.new(@registry)
    @package = Package.new(ecosystem: 'nuget', name: 'ogcapi.net.sqlserver')
    @version = @package.versions.build(number: '0.3.1')
    @maintainer = @registry.maintainers.build(login: 'foo')
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://www.nuget.org/packages/ogcapi.net.sqlserver/'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://www.nuget.org/packages/ogcapi.net.sqlserver/0.3.1'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.1/ogcapi.net.sqlserver.0.3.1.nupkg'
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
    assert_equal install_command, 'Install-Package ogcapi.net.sqlserver'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'Install-Package ogcapi.net.sqlserver -Version 0.3.1'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/index.json"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:nuget/ogcapi.net.sqlserver'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:nuget/ogcapi.net.sqlserver@0.3.1'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://api.nuget.org/v3/catalog0/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/index.json') })
    stub_request(:get, "https://api.nuget.org/v3/catalog0/page15386.json")
      .to_return({ status: 200, body: file_fixture('nuget/page15386.json') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 223
    assert_equal all_package_names.last, 'redcountersoftware.dataaccess.ravendb'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://api.nuget.org/v3/catalog0/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/index.json') })
    stub_request(:get, "https://api.nuget.org/v3/catalog0/page15386.json")
      .to_return({ status: 200, body: file_fixture('nuget/page15386.json') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 203
    assert_equal recently_updated_package_names.last, 'TS.Services.Messaging'
  end

  test 'package_metadata' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: file_fixture('nuget/query_packageid:OgcApi.Net.SqlServer') })
    # Mock .nuspec requests for all versions
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.0/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" }) # Simulate missing .nuspec
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.1/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" }) # Simulate missing .nuspec
    package_metadata = @ecosystem.package_metadata('ogcapi.net.sqlserver')
    
    assert_equal package_metadata[:name], "ogcapi.net.sqlserver"
    assert_equal package_metadata[:description], "SQL Server provider for the OGC API Features Standard implementation"
    assert_equal package_metadata[:homepage], "https://github.com/sam-is/OgcApi.Net"
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal package_metadata[:repository_url], "https://github.com/sam-is/OgcApi.Net"
    assert_equal package_metadata[:keywords_array], []
    assert_equal package_metadata[:downloads], 1331
    assert_equal package_metadata[:downloads_period], "total"
    
    # Check that metadata is present (even if .nuspec requests fail)
    metadata = package_metadata[:metadata]
    assert_not_nil metadata
    assert_equal false, metadata[:verified]
  end

  test 'package_metadata leaves verified unset when the search response has no package' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: '{"data":[]}' })
    @ecosystem.stubs(:parse_nuspec_metadata).returns(nil)

    package_metadata = @ecosystem.package_metadata('ogcapi.net.sqlserver')

    assert_not package_metadata[:metadata].key?(:verified)
  end

  test 'verified_metadata leaves verified unset when the search response omits it' do
    assert_equal({}, @ecosystem.verified_metadata({ "data" => [{ "totalDownloads" => 0 }] }))
  end

  test 'sync ignores NuGet search results for other package IDs' do
    registry = Registry.create!(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')

    %w[not or].each do |name|
      stub_nuget_search_import(name, [
        { id: 'Newtonsoft.Json', totalDownloads: 9_325_394_018, verified: true,
          owners: %w[dotnetfoundation jamesnk newtonsoft], versions: [{ version: '1.0.0', downloads: 1234 }] },
        { id: "#{name}.Extensions", totalDownloads: 200, verified: true,
          owners: ['other-owner'], versions: [{ version: '1.0.0', downloads: 200 }] }
      ])

      package = registry.sync_package(name).reload
      SyncMaintainersWorker.new.perform(package.id)

      assert_nil package.downloads
      assert_not package.metadata.key?('verified')
      assert_nil package.versions.find_by!(number: '1.0.0').metadata['downloads']
      assert_empty package.maintainers.reload
    end
  end

  test 'sync uses a case-insensitive exact NuGet search match after unrelated results' do
    registry = Registry.create!(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    stub_nuget_search_import('not', [
      { id: 'Not.Extensions', totalDownloads: 5000, verified: true,
        owners: ['other-owner'], versions: [{ version: '1.0.0', downloads: 5000 }] },
      { id: 'Not', totalDownloads: 855, verified: false,
        owners: ['UthmanRahimi'], versions: [{ version: '1.0.0', downloads: 855 }] }
    ])

    package = registry.sync_package('not').reload
    SyncMaintainersWorker.new.perform(package.id)

    assert_equal 855, package.downloads
    assert_equal false, package.metadata['verified']
    assert_equal 855, package.versions.find_by!(number: '1.0.0').metadata['downloads']
    assert_equal ['UthmanRahimi'], package.maintainers.reload.pluck(:login)
  end

  test 'sync handles an empty NuGet search response' do
    registry = Registry.create!(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    stub_nuget_search_import('not', [])

    package = registry.sync_package('not').reload
    SyncMaintainersWorker.new.perform(package.id)

    assert_nil package.downloads
    assert_not package.metadata.key?('verified')
    assert_nil package.versions.find_by!(number: '1.0.0').metadata['downloads']
    assert_empty package.maintainers.reload
  end

  test 'sync takes repository metadata from the last listed release and keeps unlisted versions' do
    registry = Registry.create!(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    entries = [
      { id: 'ApacheThrift', version: '0.25.0', listed: true, published: '2026-09-30T23:21:22.987Z' },
      { id: 'ApacheThrift', version: '1.0.0-dev', listed: false, published: '1900-01-01T00:00:00Z', deprecation: { reasons: ['Other'] } }
    ]
    registration = { items: [{ items: entries.map { |entry| { catalogEntry: entry } } }] }
    stub_request(:get, 'https://api.nuget.org/v3/registration5-gz-semver2/apachethrift/index.json')
      .to_return(body: registration.to_json)
    stub_request(:get, 'https://azuresearch-usnc.nuget.org/query?q=packageid:apachethrift')
      .to_return(body: { data: [] }.to_json)
    base = 'https://api.nuget.org/v3-flatcontainer/apachethrift'
    stub_request(:get, "#{base}/index.json").to_return(body: { versions: entries.pluck(:version) }.to_json)
    stub_request(:get, "#{base}/0.25.0/apachethrift.nuspec")
      .to_return(body: '<package><metadata><repository type="git" url="https://github.com/apache/thrift"/></metadata></package>')
    stub_request(:get, "#{base}/1.0.0-dev/apachethrift.nuspec").to_return(body: '<package><metadata/></package>')
    stub_request(:get, 'https://www.nuget.org/packages/apachethrift/').to_return(status: 200)

    package = registry.sync_package('apachethrift').reload

    assert_equal 'https://github.com/apache/thrift', package.repository_url
    assert_equal false, package.versions.find_by!(number: '1.0.0-dev').metadata['listed']
  end

  test 'package metadata treats a missing listed flag as listed' do
    stub_nuget_search_import('example', [], entries: [
      { version: '1.0.0', listed: true, description: 'Older' },
      { version: '2.0.0', description: 'Implicitly listed' },
      { version: '3.0.0', listed: false, description: 'Unlisted' }
    ])

    assert_equal 'Implicitly listed', @ecosystem.package_metadata('example')[:description]
  end

  test 'package metadata falls back to the last release when all versions are unlisted' do
    stub_nuget_search_import('example', [], entries: [
      { version: '1.0.0', listed: false, description: 'First' },
      { version: '2.0.0', listed: false, description: 'Last' }
    ])

    assert_equal 'Last', @ecosystem.package_metadata('example')[:description]
  end

  test 'package metadata uses an explicit GitHub SHA from a previous listed release' do
    marker = 'GitHub SHA: https://github.com/dotnet/corefx/tree/eede273a4dfabcea608621f5e1bbf8ad00584cfb'
    metadata = metadata_with_descriptions(
      { description: "TFS ID: 1599443, #{marker}" },
      { description: marker.upcase },
      { description: 'Regular expression engine', projectUrl: 'https://dot.net/' }
    )

    assert_equal 'https://github.com/dotnet/corefx', metadata[:repository_url]
    assert_equal 'Regular expression engine', metadata[:description]
  end

  test 'package metadata ignores ambiguous commit links within a description or across releases' do
    first = "GitHub SHA: https://github.com/example/one/tree/#{'a' * 40}"
    second = "GitHub SHA: https://github.com/example/two/tree/#{'b' * 40}"

    assert_empty metadata_with_descriptions({ description: "#{first} #{second}" })[:repository_url]
    assert_empty metadata_with_descriptions({ description: "#{first} (#{second})" })[:repository_url]
    assert_equal 'https://github.com/example/one', metadata_with_descriptions({ description: "(#{first})" })[:repository_url]
    assert_empty metadata_with_descriptions({ description: "(#{first}a)" })[:repository_url]
    assert_empty metadata_with_descriptions({ description: first }, { description: second })[:repository_url]
  end

  test 'package metadata skips unlisted releases, ordinary links and incomplete GitHub SHAs' do
    link = "https://github.com/example/one/tree/#{'a' * 40}"
    metadata = metadata_with_descriptions(
      { description: "GitHub SHA: #{link}", listed: false },
      { description: "See #{link}" },
      { description: 'GitHub SHA: https://github.com/example/one/tree/abc123' }
    )

    assert_empty metadata[:repository_url]
  end

  test 'a nuspec repository takes precedence over a description link' do
    @ecosystem.stubs(:parse_nuspec_metadata).returns(repository: { url: 'https://github.com/example/current' })
    metadata = metadata_with_descriptions({ description: "GitHub SHA: https://github.com/example/old/tree/#{'a' * 40}" })

    assert_equal 'https://github.com/example/current', metadata[:repository_url]
  end

  test 'sync preserves an existing repository when the nuspec request fails' do
    registry = Registry.create!(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    package = registry.packages.create!(name: 'example', ecosystem: 'nuget', repository_url: 'https://github.com/example/current')
    stub_nuget_search_import('example', [], entries: [
      { version: '1.0.0', listed: true, description: "GitHub SHA: https://github.com/example/old/tree/#{'a' * 40}" },
      { version: '2.0.0', listed: true, description: 'Current', projectUrl: 'https://dot.net/' }
    ])
    stub_request(:get, 'https://api.nuget.org/v3-flatcontainer/example/2.0.0/example.nuspec').to_return(status: 503)

    registry.sync_package('example', force: true)

    assert_equal 'Current', package.reload.description
    assert_equal 'https://github.com/example/current', package.repository_url
  end

  test 'an unrecognized nuspec repository stays nil without a description match' do
    @ecosystem.stubs(:parse_nuspec_metadata).returns(repository: { url: 'https://example.org/project' })

    assert_nil metadata_with_descriptions({ description: 'Example' })[:repository_url]
  end

  def metadata_with_descriptions(*entries)
    releases = entries.each_with_index.map do |entry, index|
      { 'catalogEntry' => { 'listed' => true, 'version' => "1.0.#{index}" }.merge(entry.stringify_keys) }
    end
    @ecosystem.stubs(:fetch_package_metadata).returns(name: 'example', releases: releases, download_stats: {})
    stub_request(:get, %r{https://api\.nuget\.org/v3-flatcontainer/example/}).to_return(status: 404)
    @ecosystem.package_metadata('example')
  end

  def stub_nuget_search_import(name, results, entries: nil)
    entries ||= [{
      id: name, version: '1.0.0', description: "#{name} package",
      published: '2018-12-17T13:00:31Z', listed: true, dependencyGroups: []
    }]
    registration = { items: [{ items: entries.map { |entry| { catalogEntry: entry } } }] }
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/#{name}/index.json")
      .to_return(status: 200, body: registration.to_json)
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:#{name}")
      .to_return(status: 200, body: { data: results }.to_json)
    entries.each do |entry|
      stub_request(:get, "https://api.nuget.org/v3-flatcontainer/#{name}/#{entry[:version]}/#{name}.nuspec")
        .to_return(status: 404)
    end
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/#{name}/index.json")
      .to_return(status: 200, body: { versions: entries.pluck(:version) }.to_json)
    stub_request(:get, "https://www.nuget.org/packages/#{name}/")
      .to_return(status: 200)
  end

  test 'versions_metadata' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: file_fixture('nuget/query_packageid:OgcApi.Net.SqlServer') })
    # Mock .nuspec requests for all versions
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.0/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" })
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.1/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" })
    stub_request(:get, "https://api.nuget.org/v3/catalog0/data/2022.03.25.05.13.54/ogcapi.net.sqlserver.0.3.0.json")
      .to_return({ status: 200, body: '{"packageHash":"AAAA000abc==","packageHashAlgorithm":"SHA512"}' })
    stub_request(:get, "https://api.nuget.org/v3/catalog0/data/2022.03.25.10.27.50/ogcapi.net.sqlserver.0.3.1.json")
      .to_return({ status: 200, body: '{"packageHash":"BBBB111def==","packageHashAlgorithm":"SHA512"}' })
    package_metadata = @ecosystem.package_metadata('ogcapi.net.sqlserver')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    # Test basic structure
    assert_equal 2, versions_metadata.length
    
    # Check version numbers and published dates
    assert_equal "0.3.0", versions_metadata[0][:number]
    assert_equal "2022-03-25T05:11:36.793+00:00", versions_metadata[0][:published_at]
    assert_equal "0.3.1", versions_metadata[1][:number]
    assert_equal "2022-03-25T10:25:47.79+00:00", versions_metadata[1][:published_at]
    assert_equal "sha512-AAAA000abc==", versions_metadata[0][:integrity]
    assert_equal "sha512-BBBB111def==", versions_metadata[1][:integrity]    

    # Check that metadata now includes enhanced information
    metadata_0 = versions_metadata[0][:metadata]
    assert_not_nil metadata_0
    assert_equal 92, metadata_0[:downloads]
    
    # Should have API metadata fields
    assert metadata_0.has_key?(:api_description)
    assert metadata_0.has_key?(:api_authors)
    assert metadata_0.has_key?(:api_license_expression)
    
    # Should have catalog entry ID
    assert metadata_0.has_key?(:catalog_entry_id)
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: file_fixture('nuget/query_packageid:OgcApi.Net.SqlServer') })
    # Mock .nuspec requests for all versions
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.0/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" })
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.1/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" })
    package_metadata = @ecosystem.package_metadata('ogcapi.net.sqlserver')
    dependencies_metadata = @ecosystem.dependencies_metadata('ogcapi.net.sqlserver', '0.3.0', package_metadata)

    assert_equal dependencies_metadata, [
      {:package_name=>"ogcapi.net", :requirements=>">= 0.3.0", :kind=>"runtime", :optional=>false, :ecosystem=>"nuget"},
      {:package_name=>"microsoft.data.sqlclient", :requirements=>">= 3.0.1", :kind=>"runtime", :optional=>false, :ecosystem=>"nuget"},
      {:package_name=>"nettopologysuite.io.sqlserverbytes", :requirements=>">= 2.0.0", :kind=>"runtime", :optional=>false, :ecosystem=>"nuget"}
    ]
  end

  test 'maintainer_url' do 
    assert_equal @ecosystem.maintainer_url(@maintainer), 'https://www.nuget.org/profiles/foo'
  end

  test 'newtonsoft.json package_metadata extracts comprehensive nuspec metadata' do
    # Mock the registration API response
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/newtonsoft.json/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_registration.json') })
    
    # Mock the search API response 
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:newtonsoft.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_search.json') })
    
    # Mock the .nuspec file API response (this will be called for each version)
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })
    
    package_metadata = @ecosystem.package_metadata('newtonsoft.json')
    
    # Basic package metadata should still work
    assert_equal package_metadata[:name], "newtonsoft.json"
    assert_equal package_metadata[:description], "Json.NET is a popular high-performance JSON framework for .NET"
    assert_equal package_metadata[:homepage], "https://www.newtonsoft.com/json"
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", package_metadata[:repository_url]
    
    # Enhanced package metadata from .nuspec (NuGet-specific only)
    metadata = package_metadata[:metadata]
    assert_not_nil metadata
    assert_equal true, metadata[:verified]
    
    # NuGet-specific package information
    assert_equal "Copyright © James Newton-King 2008", metadata[:copyright]
    
    # Repository information (detailed)
    repository_info = metadata[:repository]
    assert_not_nil repository_info
    assert_equal "git", repository_info[:type]
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", repository_info[:url]
    assert_equal "0a2e291c0d9c0c7675d445703e51750363a549ef", repository_info[:commit]
    
    # License information (detailed)
    license_info = metadata[:license_info]
    assert_not_nil license_info
    assert_equal "expression", license_info[:type]
    assert_equal "MIT", license_info[:text]
    
    # URLs and resources
    assert_equal "https://www.newtonsoft.com/content/images/nugeticon.png", metadata[:icon_url]
    assert_equal "packageIcon.png", metadata[:icon]
    assert_equal "README.md", metadata[:readme]
    
    # Technical information
    assert_equal "2.12", metadata[:min_client_version]
    assert_equal false, metadata[:require_license_acceptance]
  end

  test 'newtonsoft.json versions_metadata includes comprehensive nuspec data' do
    # Mock the registration API response
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/newtonsoft.json/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_registration.json') })
    
    # Mock the search API response 
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:newtonsoft.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_search.json') })
    
    # Mock the .nuspec file API response
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })
    
    package_metadata = @ecosystem.package_metadata('newtonsoft.json')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    assert_equal 1, versions_metadata.length
    
    version_metadata = versions_metadata.first
    assert_equal "13.0.3", version_metadata[:number]
    
    # Version-specific metadata
    vm = version_metadata[:metadata]
    assert_not_nil vm
    
    # Both API and .nuspec metadata should be present
    assert_not_nil vm[:api_description]
    assert_not_nil vm[:nuspec_description]
    
    # Repository information should be detailed
    repository_info = vm[:repository]
    assert_not_nil repository_info
    assert_equal "git", repository_info[:type]
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", repository_info[:url]
    
    # License information should be comprehensive
    license_info = vm[:license_info]
    assert_not_nil license_info
    assert_equal "expression", license_info[:type]
    assert_equal "MIT", license_info[:text]
    
    # Technical details
    assert_equal "2.12", vm[:min_client_version]
    assert_equal "Newtonsoft.Json", vm[:nuspec_id]
    assert_equal "Json.NET", vm[:nuspec_title]
    assert_equal "James Newton-King", vm[:nuspec_authors]
    
    # Metadata source comparison analysis
    comparison = vm[:metadata_source_comparison]
    assert_not_nil comparison
    assert comparison.has_key?(:description_differs)
    assert comparison.has_key?(:title_differs)
    assert comparison.has_key?(:authors_differs)
  end

  test 'update_versions with comprehensive nuspec metadata integration' do
    # Create a test registry and package
    registry = Registry.create(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    package = registry.packages.create!(
      name: 'newtonsoft.json',
      ecosystem: 'nuget',
      description: 'Json.NET is a popular high-performance JSON framework for .NET',
      homepage: 'https://www.newtonsoft.com/json'
    )

    # Mock all required API responses
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/newtonsoft.json/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_registration.json') })
    
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:newtonsoft.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_search.json') })
    
    # Mock .nuspec file for the version
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })

    # Before update_versions
    assert_equal 0, package.versions.count
    
    # Run update_versions which should use comprehensive metadata
    package.update_versions
    
    # After update_versions
    package.reload
    assert_equal 1, package.versions.count
    
    version = package.versions.first
    assert_equal "13.0.3", version.number
    assert_not_nil version.published_at
    
    # Check comprehensive version metadata was stored
    metadata = version.metadata
    assert_not_nil metadata
    
    # Should have both API and .nuspec fields
    assert_not_nil metadata["api_description"]
    assert_not_nil metadata["nuspec_description"]
    assert_not_nil metadata["api_authors"]
    assert_not_nil metadata["nuspec_authors"]
    
    # Should have detailed repository information
    repository_info = metadata["repository"]
    assert_not_nil repository_info
    assert_equal "git", repository_info["type"]
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", repository_info["url"]
    assert_equal "0a2e291c0d9c0c7675d445703e51750363a549ef", repository_info["commit"]
    
    # Should have structured license information
    license_info = metadata["license_info"]
    assert_not_nil license_info
    assert_equal "expression", license_info["type"]
    assert_equal "MIT", license_info["text"]
    
    # Should have technical metadata
    assert_equal "2.12", metadata["min_client_version"]
    assert_equal "Newtonsoft.Json", metadata["nuspec_id"]
    assert_equal "Json.NET", metadata["nuspec_title"]
    assert_equal "James Newton-King", metadata["nuspec_authors"]
    
    # Should have dependency information
    dependency_groups = metadata["dependency_groups"]
    assert_not_nil dependency_groups
    assert dependency_groups.is_a?(Array)
    assert dependency_groups.length > 0
    
    # Should have metadata comparison
    comparison = metadata["metadata_source_comparison"]
    assert_not_nil comparison
    assert comparison.has_key?("description_differs")
    assert comparison.has_key?("title_differs")
  end

  test 'package sync with comprehensive nuspec metadata integration' do
    # Create a test registry and package with minimal data
    registry = Registry.create(name: 'NuGet.org', url: 'https://www.nuget.org', ecosystem: 'nuget')
    package = registry.packages.create!(
      name: 'newtonsoft.json',
      ecosystem: 'nuget'
    )

    # Mock all required API responses
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/newtonsoft.json/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_registration.json') })
    
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:newtonsoft.json")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_search.json') })
    
    # Mock .nuspec file for comprehensive metadata
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })

    # Before sync - should have minimal data
    assert_nil package.repository_url
    assert_equal({}, package.metadata || {})
    
    # Run manual sync with comprehensive metadata
    ecosystem = Ecosystem::Nuget.new(registry)
    metadata = ecosystem.package_metadata('newtonsoft.json')
    package.update!(metadata.except(:releases, :download_stats, :versions))
    package.reload
    
    # After sync - should have comprehensive metadata
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", package.repository_url
    assert_equal "Json.NET is a popular high-performance JSON framework for .NET", package.description
    assert_equal "https://www.newtonsoft.com/json", package.homepage
    assert_equal "MIT", package.licenses
    
    # Check comprehensive package metadata was stored (NuGet-specific only)
    pkg_metadata = package.metadata
    assert_not_nil pkg_metadata
    
    # Should have NuGet-specific package info from .nuspec
    assert_equal "Copyright © James Newton-King 2008", pkg_metadata["copyright"]
    
    # Should have structured repository information
    repository_info = pkg_metadata["repository"]
    assert_not_nil repository_info
    assert_equal "git", repository_info["type"]
    assert_equal "https://github.com/JamesNK/Newtonsoft.Json", repository_info["url"]
    assert_equal "0a2e291c0d9c0c7675d445703e51750363a549ef", repository_info["commit"]
    
    # Should have license details
    license_info = pkg_metadata["license_info"]
    assert_not_nil license_info
    assert_equal "expression", license_info["type"]
    assert_equal "MIT", license_info["text"]
    
    # Should have resource URLs
    assert_equal "https://www.newtonsoft.com/content/images/nugeticon.png", pkg_metadata["icon_url"]
    assert_equal "packageIcon.png", pkg_metadata["icon"]
    assert_equal "README.md", pkg_metadata["readme"]
    
    # Should have technical information
    assert_equal "2.12", pkg_metadata["min_client_version"]
    assert_equal false, pkg_metadata["require_license_acceptance"]
    
    # Should have dependency summary
    dependency_summary = pkg_metadata["dependency_summary"]
    assert_not_nil dependency_summary
    assert dependency_summary.has_key?("total_dependency_groups")
    assert dependency_summary.has_key?("target_frameworks")
    assert dependency_summary.has_key?("total_dependencies")
  end

  test 'versions_metadata includes deprecation info when present' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/oldpackage/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/deprecated_package_registration.json') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:oldpackage")
      .to_return({ status: 200, body: '{"data":[]}' })
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/oldpackage/1.0.0/oldpackage.nuspec")
      .to_return({ status: 404, body: "" })
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/oldpackage/2.0.0/oldpackage.nuspec")
      .to_return({ status: 404, body: "" })

    package_metadata = @ecosystem.package_metadata('oldpackage')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal 2, versions_metadata.length

    first_version = versions_metadata.find { |v| v[:number] == "1.0.0" }
    assert_equal "deprecated", first_version[:status]
    assert_not_nil first_version[:metadata][:deprecation]
    assert_equal ["Legacy"], first_version[:metadata][:deprecation]["reasons"]
    assert_equal "This package is no longer maintained", first_version[:metadata][:deprecation]["message"]
    assert_equal "NewPackage", first_version[:metadata][:deprecation]["alternatePackage"]["id"]

    second_version = versions_metadata.find { |v| v[:number] == "2.0.0" }
    assert_equal "deprecated", second_version[:status]
    assert_includes second_version[:metadata][:deprecation]["reasons"], "CriticalBugs"
    assert_includes second_version[:metadata][:deprecation]["reasons"], "Legacy"
  end

  test 'versions_metadata sets unlisted status' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/unlistedpackage/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/unlisted_package_registration.json') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:unlistedpackage")
      .to_return({ status: 200, body: '{"data":[]}' })
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/unlistedpackage/1.0.0/unlistedpackage.nuspec")
      .to_return({ status: 404, body: "" })

    package_metadata = @ecosystem.package_metadata('unlistedpackage')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal 1, versions_metadata.length
    assert_equal "unlisted", versions_metadata.first[:status]
    assert_equal false, versions_metadata.first[:metadata][:listed]
  end

  test 'check_status returns deprecated when all listed versions are deprecated' do
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: '{"versions":["1.0.0","2.0.0"]}' })
    stub_request(:get, "https://www.nuget.org/packages/ogcapi.net.sqlserver/")
      .to_return({ status: 200, body: '' })
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/deprecated_package_registration.json') })

    @package.name = 'ogcapi.net.sqlserver'
    status = @ecosystem.check_status(@package)
    assert_equal "deprecated", status
  end

  test 'check_status returns nil when not all versions are deprecated' do
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: '{"versions":["0.3.0","0.3.1"]}' })
    stub_request(:get, "https://www.nuget.org/packages/ogcapi.net.sqlserver/")
      .to_return({ status: 200, body: '' })
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })

    status = @ecosystem.check_status(@package)
    assert_nil status
  end

  test 'deprecation_info returns deprecation details for deprecated package' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/oldpackage/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/deprecated_package_registration.json') })

    info = @ecosystem.deprecation_info('oldpackage')

    assert_equal true, info[:is_deprecated]
    assert_includes info[:message], "CriticalBugs"
    assert_includes info[:message], "Legacy"
    assert_includes info[:message], "Critical security issues found"
    assert_includes info[:message], "Use NewPackage instead"
    assert_equal ["CriticalBugs", "Legacy"], info[:reasons]
    assert_equal "NewPackage", info[:alternate_package]["id"]
  end

  test 'deprecation_info returns not deprecated for normal package' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })

    info = @ecosystem.deprecation_info('ogcapi.net.sqlserver')

    assert_equal false, info[:is_deprecated]
    assert_nil info[:message]
  end

  test 'versions_metadata skips nuspec download for existing versions' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: file_fixture('nuget/query_packageid:OgcApi.Net.SqlServer') })
    # Only stub nuspec for the NEW version (0.3.1), not the existing one (0.3.0)
    nuspec_stub_031 = stub_request(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.1/ogcapi.net.sqlserver.nuspec")
      .to_return({ status: 404, body: "" })

    package_metadata = @ecosystem.package_metadata('ogcapi.net.sqlserver')
    # Tell versions_metadata that 0.3.0 already exists
    versions_metadata = @ecosystem.versions_metadata(package_metadata, ["0.3.0"])

    assert_equal 2, versions_metadata.length

    # Existing version should have API metadata but no nuspec fields
    existing_version = versions_metadata.find { |v| v[:number] == "0.3.0" }
    assert_not_nil existing_version[:metadata]
    assert existing_version[:metadata].has_key?(:api_description)
    assert_not existing_version[:metadata].has_key?(:nuspec_id)

    # New version should still attempt nuspec download
    new_version = versions_metadata.find { |v| v[:number] == "0.3.1" }
    assert_not_nil new_version[:metadata]
    assert new_version[:metadata].has_key?(:api_description)

    # Verify nuspec for 0.3.0 was never requested
    assert_not_requested(:get, "https://api.nuget.org/v3-flatcontainer/ogcapi.net.sqlserver/0.3.0/ogcapi.net.sqlserver.nuspec")
    assert_requested(nuspec_stub_031)
  end

  test 'parse_nuspec_metadata is memoized within an instance' do
    nuspec_stub = stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })

    # Call twice with same arguments
    result1 = @ecosystem.parse_nuspec_metadata('newtonsoft.json', '13.0.3')
    result2 = @ecosystem.parse_nuspec_metadata('newtonsoft.json', '13.0.3')

    assert_not_nil result1
    assert_equal result1, result2
    # Should only have made one HTTP request
    assert_requested(nuspec_stub, times: 1)
  end

  test 'parse_nuspec_metadata does not store raw_xml' do
    stub_request(:get, "https://api.nuget.org/v3-flatcontainer/newtonsoft.json/13.0.3/newtonsoft.json.nuspec")
      .to_return({ status: 200, body: file_fixture('nuget/newtonsoft.json_nuspec.xml') })

    result = @ecosystem.parse_nuspec_metadata('newtonsoft.json', '13.0.3')

    assert_not_nil result
    assert_not result.has_key?(:raw_xml)
  end

  test 'fetch_package_metadata_uncached does not call versions_metadata' do
    stub_request(:get, "https://api.nuget.org/v3/registration5-gz-semver2/ogcapi.net.sqlserver/index.json")
      .to_return({ status: 200, body: file_fixture('nuget/ogcapi.net.sqlserver') })
    stub_request(:get, "https://azuresearch-usnc.nuget.org/query?q=packageid:ogcapi.net.sqlserver")
      .to_return({ status: 200, body: file_fixture('nuget/query_packageid:OgcApi.Net.SqlServer') })

    result = @ecosystem.fetch_package_metadata_uncached('ogcapi.net.sqlserver')

    # Should have releases but not pre-computed versions
    assert result[:releases].any?
    assert_nil result[:versions]
    # Should not have requested any nuspec files
    assert_not_requested(:get, /v3-flatcontainer.*nuspec/)
  end
end
