require "test_helper"

class JuliaTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia')
    @ecosystem = Ecosystem::Julia.new(@registry)
    @package = Package.new(ecosystem: 'julia', name: 'Inequality', metadata: {slug: 'xDAp7'}, repository_url: "https://github.com/JosepER/Inequality.jl")
    @version = @package.versions.build(number: '0.0.4')
  end

  def stub_registry_toml(**response)
    stub_request(:get, Ecosystem::Julia::REGISTRY_TOML_URL)
      .to_return({ status: 200, body: file_fixture('julia/Registry.toml') }.merge(response))
  end

  test 'oversized download statistics log the failure' do
    stub_request(:get, 'https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz')
      .to_return(body: Zlib.gzip("package_uuid,request_count\nexample,1\n"))
    Rails.logger.expects(:warn).with(regexp_matches(/Julia download statistics unavailable: Decoded file too large/))
    stub_const(BoundedArchive, :MAX_BUFFERED_BYTES, 8) do
      assert_nil @ecosystem.fetch_downloads('example')
    end
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, "https://juliahub.com/ui/Packages/General/Inequality/"
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, "https://juliahub.com/ui/Packages/General/Inequality/0.0.4"
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_nil download_url
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "https://docs.juliahub.com/General/Inequality/stable/"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "https://docs.juliahub.com/General/Inequality/0.0.4/"
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'Pkg.add("Inequality")'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, "Pkg.add(\"Inequality@0.0.4\")"
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://juliahub.com/docs/General/Inequality/stable/pkg.json"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:julia/Inequality'
    assert Purl.parse(purl)
  end

  test 'purl includes the package uuid' do
    registry = Registry.create!(default: true, name: 'juliahub.com', url: 'https://juliahub.com', ecosystem: 'julia')
    package = registry.packages.create!(ecosystem: 'julia', name: 'Dates', metadata: { 'uuid' => 'ade2ca70-3891-5945-98fb-dc099432e06a' })
    version = package.versions.create!(number: '1.9.0')

    assert_equal 'pkg:julia/Dates?uuid=ade2ca70-3891-5945-98fb-dc099432e06a', package.purl
    assert_equal 'pkg:julia/Dates@1.9.0?uuid=ade2ca70-3891-5945-98fb-dc099432e06a', registry.purl(package, version)
  end

  test 'purl includes the uuid alongside repository_url for non-default registries' do
    registry = Registry.create!(default: false, name: 'other.julia', url: 'https://other.julia', ecosystem: 'julia')
    package = registry.packages.create!(ecosystem: 'julia', name: 'Dates', metadata: { 'uuid' => 'ade2ca70-3891-5945-98fb-dc099432e06a' })

    assert_equal 'pkg:julia/Dates?repository_url=https://other.julia&uuid=ade2ca70-3891-5945-98fb-dc099432e06a', package.purl
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:julia/Inequality@0.0.4'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_registry_toml
    all_package_names = @ecosystem.all_package_names
    assert_equal 7427, all_package_names.length
    assert_equal 'REPLTreeViews', all_package_names.first
    assert_equal 'QPALM_jll', all_package_names.last
    assert_includes all_package_names, 'DataFrames'
    assert_not_requested(:get, "https://juliahub.com/app/packages/info")
  end

  test 'packages keeps the uuid and path of each registry entry' do
    stub_registry_toml
    assert_equal({ 'name' => 'Inequality', 'uuid' => '131cd6a8-f02b-4a66-8ce5-0a80ec47b73f', 'path' => 'I/Inequality' },
                 @ecosystem.fetch_package_metadata('Inequality'))
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://github.com/JuliaRegistries/General/commits/master/Registry.toml.atom")
      .to_return({ status: 200, body: file_fixture('julia/Registry.toml.atom') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 20
    assert_equal recently_updated_package_names.last, 'Inequality'
  end

  test 'package_metadata' do
    stub_registry_toml
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/stable/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/pkg.json') })
    stub_request(:get, "https://pkgs.genieframework.com/api/v1/badge/Inequality")
      .to_return({ status: 200, body: file_fixture('julia/Inequality') })
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })

    package_metadata = @ecosystem.package_metadata('Inequality')

    assert_equal package_metadata[:name], "Inequality"
    assert_equal package_metadata[:description], "Julia package for computing inequality indicators"
    assert_equal package_metadata[:homepage], ""
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal package_metadata[:repository_url], "https://github.com/JosepER/Inequality.jl"
    assert_equal package_metadata[:keywords_array], []
    assert_equal package_metadata[:downloads], 33
    assert_equal package_metadata[:downloads_period], "last-month"
  end

  test 'fetch_downloads' do
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })
    assert_equal @ecosystem.fetch_downloads('131cd6a8-f02b-4a66-8ce5-0a80ec47b73f'), 33
  end

  test 'fetch_downloads returns nil for unknown uuid' do
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })
    assert_nil @ecosystem.fetch_downloads('00000000-0000-0000-0000-000000000000')
  end

  test 'fetch_downloads returns nil for blank uuid' do
    assert_nil @ecosystem.fetch_downloads(nil)
    assert_nil @ecosystem.fetch_downloads('')
  end

  test 'versions_metadata' do
    stub_registry_toml
    stub_request(:get, "https://pkgs.genieframework.com/api/v1/badge/Inequality")
      .to_return({ status: 200, body: file_fixture('julia/Inequality') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/JosepER/Inequality.jl")
      .to_return({ status: 200, body: file_fixture('julia/lookup?url=https:%2F%2Fgithub.com%2FJosepER%2FInequality.jl') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/hosts/GitHub/repositories/JosepER/Inequality.jl/tags")
      .to_return({ status: 200, body: file_fixture('julia/tags') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/stable/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/pkg.json') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/versions.json")
      .to_return({ status: 200, body: file_fixture('julia/versions.json') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/0.0.4/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/0.0.4.pkg.json') })
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })
    package_metadata = @ecosystem.package_metadata('Inequality')

    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [{number: "0.0.4", published_at: "Apr 2022", licenses: "MIT", metadata: {slug: "xDAp7", uuid: "131cd6a8-f02b-4a66-8ce5-0a80ec47b73f"}}]
  end

  test 'dependencies_metadata' do
    stub_registry_toml
    stub_request(:get, "https://pkgs.genieframework.com/api/v1/badge/Inequality")
      .to_return({ status: 200, body: file_fixture('julia/Inequality') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/stable/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/pkg.json') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/0.0.4/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/0.0.4.pkg.json') })
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })
    package_metadata = @ecosystem.package_metadata('Inequality')
    dependencies_metadata = @ecosystem.dependencies_metadata('Inequality', '0.0.4', package_metadata)

    assert_equal dependencies_metadata, [
      {package_name: "DataFrames", requirements: "1.3.0-1", kind: "runtime", ecosystem: "julia"},
      {package_name: "Documenter", requirements: "0.27", kind: "runtime", ecosystem: "julia"},
      {package_name: "Statistics", requirements: "1", kind: "runtime", ecosystem: "julia"},
      {package_name: "StatsBase", requirements: "0.33", kind: "runtime", ecosystem: "julia"},
      {package_name: "julia", requirements: "1", kind: "runtime", ecosystem: "julia"}
    ]
  end

  test 'versions_metadata skips existing versions' do
    stub_registry_toml
    stub_request(:get, "https://pkgs.genieframework.com/api/v1/badge/Inequality")
      .to_return({ status: 200, body: file_fixture('julia/Inequality') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/JosepER/Inequality.jl")
      .to_return({ status: 200, body: file_fixture('julia/lookup?url=https:%2F%2Fgithub.com%2FJosepER%2FInequality.jl') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/hosts/GitHub/repositories/JosepER/Inequality.jl/tags")
      .to_return({ status: 200, body: file_fixture('julia/tags') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/stable/pkg.json")
      .to_return({ status: 200, body: file_fixture('julia/pkg.json') })
    stub_request(:get, "https://juliahub.com/docs/General/Inequality/versions.json")
      .to_return({ status: 200, body: file_fixture('julia/versions.json') })
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })
    package_metadata = @ecosystem.package_metadata('Inequality')

    # Pass "0.0.4" as existing - should skip the per-version pkg.json fetch
    versions_metadata = @ecosystem.versions_metadata(package_metadata, ["0.0.4"])

    assert_equal [], versions_metadata
    # Should NOT have fetched the per-version pkg.json
    assert_not_requested(:get, "https://juliahub.com/docs/General/Inequality/0.0.4/pkg.json")
  end

  test 'all_package_names raises when the registry catalog returns an error' do
    stub_registry_toml(status: 401, body: 'Unauthorized')

    error = assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names }
    assert_match 'HTTP 401', error.message
  end

  test 'all_package_names raises when the catalog cannot be fetched' do
    stub_request(:get, Ecosystem::Julia::REGISTRY_TOML_URL).to_timeout

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names }
  end

  test 'all_package_names raises when the catalog is not valid TOML' do
    stub_registry_toml(body: 'packages = {')

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names }
  end

  test 'all_package_names raises when the catalog lists no packages' do
    stub_registry_toml(body: "name = \"General\"\n[packages]\n")

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names }
  end

  test 'all_package_names raises when no catalog entry has a name and fetches again on the next call' do
    stub_registry_toml(body: "[packages]\n131cd6a8-f02b-4a66-8ce5-0a80ec47b73f = { path = \"I/Inequality\" }\n")

    2.times { assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names } }
    assert_requested(:get, Ecosystem::Julia::REGISTRY_TOML_URL, times: 2)
  end

  test 'a failed catalog fetch is retried on the next call' do
    stub_request(:get, Ecosystem::Julia::REGISTRY_TOML_URL)
      .to_return({ status: 503, body: '' }, { status: 200, body: file_fixture('julia/Registry.toml') })

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.all_package_names }
    assert_equal 7427, @ecosystem.all_package_names.length
  end

  test 'package_metadata raises when the catalog is unavailable instead of reporting a missing package' do
    stub_registry_toml(status: 401, body: 'Unauthorized')

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @ecosystem.package_metadata('DataFrames') }
  end

  test 'sync_packages stops before syncing any name when the catalog is unavailable' do
    stub_registry_toml(status: 401, body: 'Unauthorized')
    @registry.save!

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @registry.sync_packages(['DataFrames', 'JSON']) }
    assert_equal 0, @registry.packages.count
  end

  test 'sync_missing_packages raises a catalog failure instead of finishing with no names' do
    stub_registry_toml(status: 401, body: 'Unauthorized')
    @registry.save!

    assert_raises(Ecosystem::Julia::CatalogUnavailable) { @registry.sync_missing_packages }
    assert_requested(:get, Ecosystem::Julia::REGISTRY_TOML_URL, times: 1)
  end

  test 'a catalog failure does not stop the sync of the registries after it' do
    stub_registry_toml(status: 401, body: 'Unauthorized')
    @registry.save!
    other = Registry.new(name: 'other.example', url: 'https://other.example', ecosystem: 'npm')
    other.expects(:sync_missing_packages_async)
    scope = stub
    scope.stubs(:find_each).multiple_yields([@registry], [other])
    Registry.stubs(:frequently_synced).returns(scope)
    Rails.logger.stubs(:error)
    Rails.logger.expects(:error).with(regexp_matches(/Package sync failed for juliahub.com: Ecosystem::Base::CatalogUnavailable: .*HTTP 401/))

    Registry.sync_all_missing_packages_async
  end

  test 'other errors from a Julia sync still stop the sweep' do
    @registry.save!
    @registry.expects(:sync_missing_packages_async).raises(ArgumentError, 'boom')
    scope = stub
    scope.stubs(:find_each).yields(@registry)
    Registry.stubs(:frequently_synced).returns(scope)

    assert_raises(ArgumentError) { Registry.sync_all_missing_packages_async }
  end

  test 'check_status falls back to the docs endpoint when the catalog is unavailable' do
    stub_registry_toml(status: 401, body: 'Unauthorized')
    stub_request(:head, "https://juliahub.com/docs/General/Inequality/stable/pkg.json").to_return(status: 200)

    assert_nil @ecosystem.check_status(@package)
  end

  test 'check_status reports a package missing from the catalog and the docs as removed' do
    stub_registry_toml
    stub_request(:head, "https://juliahub.com/docs/General/NotARealPackage/stable/pkg.json").to_return(status: 404)

    assert_equal 'removed', @ecosystem.check_status(Package.new(ecosystem: 'julia', name: 'NotARealPackage'))
  end

  test 'map_package_metadata takes the uuid from the registry entry' do
    stub_registry_toml
    stub_request(:get, "https://juliahub.com/docs/General/JSON/stable/pkg.json").to_return(status: 404, body: '')
    stub_request(:get, "https://julialang-logs.s3.amazonaws.com/public_outputs/current/package_requests_by_date.csv.gz")
      .to_return({ status: 200, body: file_fixture('julia/package_requests_by_date.csv.gz') })

    metadata = @ecosystem.package_metadata('JSON')

    assert_equal 'JSON', metadata[:name]
    assert_equal '682c06a0-de6a-54ab-a142-c8b1cf79cde6', metadata[:metadata][:uuid]
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_registry_toml

    # Fetch metadata first to populate the cache
    @ecosystem.fetch_package_metadata('Inequality')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The docs endpoint should NOT have been hit
    assert_not_requested(:head, "https://juliahub.com/docs/General/Inequality/stable/pkg.json")
  end
end
