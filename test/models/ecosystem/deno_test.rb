require "test_helper"

class DenoTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'deno.land', url: 'https://deno.land', ecosystem: 'deno')
    @ecosystem = Ecosystem::Deno.new(@registry)
    @package = Package.new(ecosystem: 'deno', name: 'deno_es')
    @version = @package.versions.build(number: 'v0.4.2')
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, "https://deno.land/x/deno_es"
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, "https://deno.land/x/deno_es@v0.4.2"
  end

  test 'download_url' do
    version = @package.versions.build(number: 'v0.4.2', metadata: {
      'source_type' => 'github',
      'source_repository' => 'denosaurs/deno_es',
      'source_ref' => 'v0.4.2'
    })
    assert_equal 'https://codeload.github.com/denosaurs/deno_es/tar.gz/refs/tags/v0.4.2', @ecosystem.download_url(@package, version)
  end

  test 'download_url without version returns nil' do
    assert_nil @ecosystem.download_url(@package)
  end

  test 'download_url returns nil for non-github source' do
    version = @package.versions.build(number: 'v0.4.2', metadata: { 'source_type' => 'other' })
    assert_nil @ecosystem.download_url(@package, version)
  end
  test 'versions_metadata captures github source for download_url' do
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.2/meta/meta.json")
      .to_return(status: 200, body: '{"uploaded_at":"2021-01-01T00:00:00Z","upload_options":{"type":"github","repository":"denosaurs/deno_es","ref":"v0.4.2"}}')
    vm = @ecosystem.versions_metadata({ name: 'deno_es', versions: ['v0.4.2'] })
    assert_equal 'github', vm.first[:metadata]['source_type']
    assert_equal 'denosaurs/deno_es', vm.first[:metadata]['source_repository']
    assert_equal 'v0.4.2', vm.first[:metadata]['source_ref']
  end
  test 'download_url returns nil when metadata missing' do
    version = @package.versions.build(number: 'v0.4.2', metadata: {})
    assert_nil @ecosystem.download_url(@package, version)
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, 'https://doc.deno.land/https://deno.land/x/deno_es/mod.ts'
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, 'https://doc.deno.land/https://deno.land/x/deno_es@v0.4.2/mod.ts'
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_nil install_command
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_nil install_command
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url,  "https://cdn.deno.land/deno_es/meta/versions.json"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:deno/deno_es'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:deno/deno_es@v0.4.2'
    assert Purl.parse(purl)
  end

  test 'the archive has no discovery feed' do
    assert_empty @ecosystem.all_package_names
    assert_empty @ecosystem.recently_updated_package_names
  end

  test 'package_metadata' do
    stub_request(:get, "https://cdn.deno.land/deno_es/meta/versions.json")
      .to_return({ status: 200, body: file_fixture('deno/versions.json') })
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.3/meta/meta.json")
      .to_return({ status: 200, body: file_fixture('deno/meta.json.2') })
    package_metadata = @ecosystem.package_metadata('deno_es')
    
    assert_equal package_metadata[:name], "deno_es"
    assert_equal %w[v0.4.3 v0.4.2 v0.4.1], package_metadata[:versions]
    assert_not package_metadata.key?(:description)
    assert_not package_metadata.key?(:keywords)
    assert_nil package_metadata[:homepage]
    assert_nil package_metadata[:licenses]
    assert_equal package_metadata[:repository_url], "https://github.com/jiawei397/deno_es"
    assert_nil package_metadata[:keywords_array]
  end

  test 'versions_metadata' do
    stub_request(:get, "https://cdn.deno.land/deno_es/meta/versions.json")
      .to_return({ status: 200, body: file_fixture('deno/versions.json') })
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.3/meta/meta.json")
      .to_return({ status: 200, body: file_fixture('deno/meta.json.2') })
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.2/meta/meta.json")
      .to_return({ status: 200, body: file_fixture('deno/meta.json') })
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.1/meta/meta.json")
      .to_return({ status: 200, body: file_fixture('deno/meta.json.1') })
    package_metadata = @ecosystem.package_metadata('deno_es')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [
      {:number=>"v0.4.3", :published_at=>"2022-05-07T07:05:25.556Z", :metadata=>{"source_type"=>"github", "source_repository"=>"jiawei397/deno_es", "source_ref"=>"v0.4.3"}},
      {:number=>"v0.4.2", :published_at=>"2022-03-25T06:16:54.883Z", :metadata=>{"source_type"=>"github", "source_repository"=>"jiawei397/deno_es", "source_ref"=>"v0.4.2"}},
      {:number=>"v0.4.1", :published_at=>"2022-01-18T05:37:36.728Z", :metadata=>{"source_type"=>"github", "source_repository"=>"jiawei397/deno_es", "source_ref"=>"v0.4.1"}}
    ]
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.3/meta/meta.json")
      .to_return({ status: 200, body: file_fixture('deno/meta.json.2') })

    stub_request(:get, "https://cdn.deno.land/deno_es/meta/versions.json")
      .to_return(status: 200, body: file_fixture('deno/versions.json'))
    @ecosystem.package_metadata('deno_es')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    assert_requested(:get, "https://cdn.deno.land/deno_es/meta/versions.json", times: 1)
  end

  test 'failed CDN requests do not imply removal or availability' do
    [404, 429, 503, 200].each do |status|
      stub_request(:get, @ecosystem.check_status_url(@package)).to_return(status: status, body: '{}')
      assert_equal false, Ecosystem::Deno.new(@registry).check_status(@package)
    end
  end

  test 'a DNS failure leaves the stored package status unchanged' do
    @registry.save!
    package = @registry.packages.create!(name: 'deno_es', ecosystem: 'deno', status: 'removed')
    stub_request(:get, @ecosystem.check_status_url(package)).to_raise(Faraday::ConnectionFailed)
    package.check_status
    assert_equal 'removed', package.reload.status
  end

  test 'missing release details do not discard a valid version list or overwrite the repository' do
    stub_request(:get, @ecosystem.check_status_url(@package))
      .to_return(status: 200, body: file_fixture('deno/versions.json'))
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.3/meta/meta.json")
      .to_return(status: 404, body: "Not Found")
    metadata = @ecosystem.package_metadata(@package.name)
    assert_equal 3, metadata[:versions].size
    assert_not metadata.key?(:repository_url)
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://cdn.deno.land/deno_es/versions/v0.4.2/meta/deps_v2.json")
      .to_return({ status: 200, body: file_fixture('deno/deps_v2.json') })
    dependencies_metadata = @ecosystem.dependencies_metadata('deno_es', 'v0.4.2', {})

    assert_equal dependencies_metadata, [
      {:package_name=>"jw_fetch", :requirements=>"v0.2.5", :kind=>"runtime", :ecosystem=>"deno"},
      {:package_name=>"deno_es", :requirements=>"v0.4.2", :kind=>"runtime", :ecosystem=>"deno"},
      {:package_name=>"deno_mock", :requirements=>"v2.0.0", :kind=>"runtime", :ecosystem=>"deno"}
    ]
  end
end
