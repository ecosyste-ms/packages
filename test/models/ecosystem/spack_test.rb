require "test_helper"

class SpackTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Spack.io', url: 'https://packages.spack.io', ecosystem: 'spack')
    @ecosystem = Ecosystem::Spack.new(@registry)
    @package = Package.new(ecosystem: 'spack', name: '3proxy')
    @version = @package.versions.build(number: '0.8.13', metadata: {download_url: "https://github.com/z3APA3A/3proxy/archive/0.8.13.tar.gz"})
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://packages.spack.io/package.html?name=3proxy'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://packages.spack.io/package.html?name=3proxy'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, "https://github.com/z3APA3A/3proxy/archive/0.8.13.tar.gz"
  end

  test 'download_url with array' do
    version_with_array = @package.versions.build(number: '0.8.14', metadata: {download_url: ["https://github.com/z3APA3A/3proxy/archive/0.8.14.tar.gz", "https://mirror.example.com/0.8.14.tar.gz"]})
    download_url = @ecosystem.download_url(@package, version_with_array)
    assert_equal download_url, "https://github.com/z3APA3A/3proxy/archive/0.8.14.tar.gz"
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
    assert_equal install_command, 'spack install 3proxy'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'spack install 3proxy@0.8.13'
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:spack/3proxy'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:spack/3proxy@0.8.13'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://packages.spack.io/data/repology.json")
      .to_return({ status: 200, body: file_fixture('spack/repology.json') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 6438
    assert_equal all_package_names.last, 'zziplib'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://github.com/spack/spack-packages/commits/develop.atom")
      .to_return({ status: 200, body: file_fixture('spack/develop.atom') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal 21, recently_updated_package_names.length
    assert_equal 'lz4', recently_updated_package_names.first
    assert_equal 'py-kornia-rs', recently_updated_package_names.last
    assert_includes recently_updated_package_names, 'py-meegkit'
    assert_includes recently_updated_package_names, 'py-hedtools'
    assert_not_requested(:get, "https://github.com/spack/spack/commits/develop.atom")
  end

  test 'recent package sync queues packages from the package repository feed' do
    @registry.save!
    stub_request(:get, "https://github.com/spack/spack-packages/commits/develop.atom")
      .to_return({ status: 200, body: file_fixture('spack/develop.atom') })
    SyncPackageWorker.clear

    @registry.sync_recently_updated_packages_async

    jobs = SyncPackageWorker.jobs.map { |job| job['args'] }
    assert_equal 21, jobs.length
    assert_includes jobs, [@registry.id, 'lz4', true]
    assert_includes jobs, [@registry.id, 'py-meegkit', true]
    assert_includes jobs, [@registry.id, 'node-js', true]
    assert_includes jobs, [@registry.id, 'py-hedtools', true]
    assert_equal jobs.uniq, jobs
  ensure
    SyncPackageWorker.clear
  end

  test 'recently_updated_package_names handles an unavailable package feed' do
    stub_request(:get, "https://github.com/spack/spack-packages/commits/develop.atom").to_timeout

    assert_empty @ecosystem.recently_updated_package_names
  end

  test 'recent package sync ignores action labels while retaining additional packages' do
    @registry.save!
    stub_request(:get, 'https://github.com/spack/spack-packages/commits/develop.atom')
      .to_return(status: 200, body: <<~XML)
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><title>3proxy: fix: repair checksum</title></entry>
          <entry><title>py-mne-bids: add version and py-hedtools: new package</title></entry>
          <entry><title>py-hedtools: update dependencies</title></entry>
        </feed>
      XML
    SyncPackageWorker.clear

    @registry.sync_recently_updated_packages_async

    assert_equal ['3proxy', 'py-mne-bids', 'py-hedtools'].map { |name| [@registry.id, name, true] },
      SyncPackageWorker.jobs.map { |job| job['args'] }
  ensure
    SyncPackageWorker.clear
  end

  test 'package_metadata' do
    stub_request(:get, "https://packages.spack.io/data/repology.json")
      .to_return({ status: 200, body: file_fixture('spack/repology.json') })
    stub_request(:get, "https://packages.spack.io/data/packages/3proxy.json")
      .to_return({ status: 200, body: file_fixture('spack/3proxy.json') })
    package_metadata = @ecosystem.package_metadata('3proxy')
    
    assert_equal package_metadata[:name], "3proxy"
    assert_equal package_metadata[:description], "3proxy - tiny free proxy server\n"
    assert_equal package_metadata[:homepage], "https://3proxy.org"
    assert_equal package_metadata[:licenses], []
    assert_nil package_metadata[:repository_url]
    assert_nil package_metadata[:keywords_array]
  end

  test 'a repository homepage is also the repository URL' do
    url = 'https://github.com/adplug/libbinio'
    metadata = @ecosystem.map_package_metadata('name' => 'libbinio', 'homepages' => [url])

    assert_equal url, metadata[:homepage]
    assert_equal url, metadata[:repository_url]
  end

  test 'a later repository URL preserves the first homepage' do
    metadata = @ecosystem.map_package_metadata(
      'name' => '3proxy',
      'homepages' => ['https://3proxy.org', 'https://github.com/z3APA3A/3proxy.git']
    )

    assert_equal 'https://3proxy.org', metadata[:homepage]
    assert_equal 'https://github.com/z3APA3A/3proxy', metadata[:repository_url]
  end

  test 'GitHub Pages paths do not identify the source repository' do
    homepage = 'https://noaa-emc.github.io/NCEPLIBS/NCEPLIBS-w3nco/'
    repository = 'https://github.com/NOAA-EMC/NCEPLIBS-w3nco'
    metadata = @ecosystem.map_package_metadata('name' => 'w3nco', 'homepages' => [homepage])

    assert_equal homepage, metadata[:homepage]
    assert_nil metadata[:repository_url]

    metadata = @ecosystem.map_package_metadata('name' => 'w3nco', 'homepages' => [homepage, repository])
    assert_equal homepage, metadata[:homepage]
    assert_equal repository, metadata[:repository_url]
  end

  test 'missing homepages leave both URLs unset' do
    metadata = @ecosystem.map_package_metadata('name' => 'example')

    assert_nil metadata[:homepage]
    assert_nil metadata[:repository_url]
  end

  test 'versions_metadata' do
    stub_request(:get, "https://packages.spack.io/data/repology.json")
      .to_return({ status: 200, body: file_fixture('spack/repology.json') })
    stub_request(:get, "https://packages.spack.io/data/packages/3proxy.json")
      .to_return({ status: 200, body: file_fixture('spack/3proxy.json') })
    package_metadata = @ecosystem.package_metadata('3proxy')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    assert_equal versions_metadata, [
      {:number=>"0.8.13", :integrity=>"sha256-a6d3cf9dd264315fa6ec848f6fe6c9057db005ce4ca8ed1deb00f6e1c3900f88", :metadata=>{:download_url=>"https://github.com/z3APA3A/3proxy/archive/0.8.13.tar.gz"}},
      {:number=>"0.8.12", :integrity=>"sha256-c2ad3798b4f0df06cfcc7b49f658304e451d60e4834e2705ef83ddb85a03f849", :metadata=>{:download_url=>"https://github.com/z3APA3A/3proxy/archive/0.8.12.tar.gz"}},
      {:number=>"0.8.11", :integrity=>"sha256-fc4295e1a462baa61977fcc21747db7861c4e3d0dcca86cbaa3e06017e5c66c9", :metadata=>{:download_url=>"https://github.com/z3APA3A/3proxy/archive/0.8.11.tar.gz"}}
    ]
  end

  test 'versions_metadata with a version without sha256' do
    stub_request(:get, "https://packages.spack.io/data/repology.json")
      .to_return({ status: 200, body: { packages: { kokkos: { version: [
        { version: '5.3.1', downloads: ['https://github.com/kokkos/kokkos/releases/download/5.3.1/kokkos-5.3.1.tar.gz'] },
        { version: 'develop', branch: 'develop', repositories: [{ type: 'git', url: 'https://github.com/kokkos/kokkos.git', branch: 'develop' }] }
      ] } } }.to_json })
    stub_request(:get, "https://packages.spack.io/data/packages/kokkos.json")
      .to_return({ status: 200, body: { versions: [
        { name: 'develop', branch: 'develop' },
        { name: '5.3.1', sha256: '7b0f5499a9543ceb2d3741f5c7f07e02821bf1954499ded4d4223054953f8998' }
      ] }.to_json })
    package_metadata = @ecosystem.package_metadata('kokkos')

    assert_equal @ecosystem.versions_metadata(package_metadata), [
      {:number=>"5.3.1", :integrity=>"sha256-7b0f5499a9543ceb2d3741f5c7f07e02821bf1954499ded4d4223054953f8998", :metadata=>{:download_url=>"https://github.com/kokkos/kokkos/releases/download/5.3.1/kokkos-5.3.1.tar.gz"}},
      {:number=>"develop", :integrity=>nil, :metadata=>{:download_url=>nil}}
    ]
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://packages.spack.io/data/repology.json")
      .to_return({ status: 200, body: file_fixture('spack/repology.json') })
    stub_request(:get, "https://packages.spack.io/data/packages/3proxy.json")
      .to_return({ status: 200, body: file_fixture('spack/3proxy.json') })
    package_metadata = @ecosystem.package_metadata('3proxy')
    dependencies_metadata = @ecosystem.dependencies_metadata('3proxy', '0.8.13', package_metadata)

    assert_equal dependencies_metadata, [
      {:package_name=>"autoconf", :requirements=>"*", :kind=>"runtime", :ecosystem=>"spack"},
      {:package_name=>"automake", :requirements=>"*", :kind=>"runtime", :ecosystem=>"spack"},
      {:package_name=>"libtool", :requirements=>"*", :kind=>"runtime", :ecosystem=>"spack"},
      {:package_name=>"m4", :requirements=>"*", :kind=>"runtime", :ecosystem=>"spack"}
    ]
  end
end
