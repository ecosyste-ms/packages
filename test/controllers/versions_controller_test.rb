require 'test_helper'

class VersionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @package = @registry.packages.create(ecosystem: 'cargo', name: 'rand')
    @version = @package.versions.create(number: '1.0.0', metadata: {foo: 'bar'})
  end

  test 'get version of a package' do
    stub_request(:get, "https://archives.ecosyste.ms/api/v1/archives/list?url=https://crates.io/api/v1/crates/rand/1.0.0/download").
      to_return(status: 200, body: file_fixture('list?url=https:%2F%2Fcrates.io%2Fapi%2Fv1%2Fcrates%2Frand%2F1.0.0%2Fdownload'))

    get registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success
    assert_template 'versions/show', file: 'versions/show.html.erb'
  end

  test 'the version page follows shared tag refreshes without a package change' do
    stub_request(:get, "https://archives.ecosyste.ms/api/v1/archives/list?url=https://crates.io/api/v1/crates/rand/1.0.0/download").
      to_return(status: 200, body: "[]")
    @package.update!(repo_metadata: {id: 42})
    Repository.sync_tags(@package.repo_metadata, [{"name" => "v1.0.0"}], Time.current)
    path = registry_package_version_path(@registry, @package, @version)
    get path
    assert_response :success
    assert_select "td", text: "v1.0.0"
    etag = response.headers.fetch("ETag")
    Repository.sync_tags(@package.repo_metadata, [], Time.current)
    get path, headers: {"If-None-Match" => etag}
    assert_response :success
    assert_select "td", text: "v1.0.0", count: 0
  end

  test 'get recent versions' do
    get versions_registry_path(id: @registry.name)
    assert_response :success
    assert_template 'versions/recent', file: 'versions/recent.html.erb'
  end

  test 'show a SwiftPM version with its documentation link' do
    registry = Registry.create!(name: 'swiftpackageindex.com', url: 'https://swiftpackageindex.com', ecosystem: 'swiftpm')
    package = registry.packages.create!(name: 'github.com/vishalkevin11/TTDateFormatter', ecosystem: 'swiftpm')
    version = package.versions.create!(number: '1.0.0', registry: registry)

    get registry_package_version_path(registry_id: registry.name, package_id: package.name, id: version.number)

    assert_response :success
    assert_select 'a[href=?]', 'https://swiftpackageindex.com/vishalkevin11/TTDateFormatter/1.0.0/documentation', text: 'Documentation'
  end

  test 'get version with dependencies containing nil kind' do
    @version.dependencies.create(package_name: 'dep1', ecosystem: 'cargo', requirements: '>= 1.0', kind: 'runtime')
    @version.dependencies.create(package_name: 'dep2', ecosystem: 'cargo', requirements: '>= 2.0', kind: nil)
    @version.dependencies.create(package_name: 'dep3', ecosystem: 'cargo', requirements: '>= 3.0', kind: 'development')

    stub_request(:get, "https://archives.ecosyste.ms/api/v1/archives/list?url=https://crates.io/api/v1/crates/rand/1.0.0/download").
      to_return(status: 200, body: file_fixture('list?url=https:%2F%2Fcrates.io%2Fapi%2Fv1%2Fcrates%2Frand%2F1.0.0%2Fdownload'))

    get registry_package_version_path(registry_id: @registry.name, package_id: @package.name, id: '1.0.0')
    assert_response :success
    assert_template 'versions/show', file: 'versions/show.html.erb'
  end

  test 'list versions for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )
    pypi_version = pypi_package.versions.create(number: '1.0.0')

    get registry_package_versions_path(registry_id: pypi_registry.name, package_id: 'tomli_w')
    assert_response :success
  end

  test 'get version for pypi package with underscore in name' do
    pypi_registry = Registry.create(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    pypi_package = pypi_registry.packages.create(
      ecosystem: 'pypi',
      name: 'tomli-w',
      metadata: { 'normalized_name' => 'tomli-w' }
    )
    pypi_version = pypi_package.versions.create(number: '1.0.0')

    stub_request(:get, /archives\.ecosyste\.ms/).to_return(status: 200, body: '[]')

    get registry_package_version_path(registry_id: pypi_registry.name, package_id: 'tomli_w', id: '1.0.0')
    assert_response :success
  end
end
