require "test_helper"

class CocoapodsTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Cocoapod.org', url: 'https://cocoapods.org', ecosystem: 'cocoapods')
    @ecosystem = Ecosystem::Cocoapods.new(@registry)
    @package = Package.new(ecosystem: 'cocoapods', name: 'Foo')
    @version = @package.versions.build({:number=>"1.0.7", :published_at=>"2019-01-01T11:52:18.000Z", :metadata=>{:sha=>"fc91bdd33fa5019c4b9a0d0bbe359816872cd89c", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.0.7"}})
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://cocoapods.org/pods/Foo'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://cocoapods.org/pods/Foo'
  end

  test 'normalized_package_name resolves subspecs to the root pod and keeps root names nil' do
    assert_equal 'KSCrash', Ecosystem::Cocoapods.normalized_package_name('KSCrash/Reporting/Filters')
    assert_equal 'kscrash', Ecosystem::Cocoapods.normalized_package_name('kscrash/Reporting')
    assert_nil Ecosystem::Cocoapods.normalized_package_name('KSCrash')
    assert_nil Ecosystem::Cocoapods.normalized_package_name('UIView+BooleanAnimations')
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, "https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.0.7"
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "https://cocoadocs.org/docsets/Foo/"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "https://cocoadocs.org/docsets/Foo/1.0.7"
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'pod try Foo'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'pod try Foo'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://cocoapods.org/pods/Foo"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:cocoapods/Foo'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:cocoapods/Foo@1.0.7'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://cdn.cocoapods.org/all_pods.txt")
      .to_return({ status: 200, body: file_fixture('cocoapods/all_pods.txt') })
    all_package_names = @ecosystem.all_package_names

    assert_equal all_package_names.length, 85191
    assert_equal all_package_names.last, '🕕'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://github.com/CocoaPods/Specs/commits/master.atom")
      .to_return({ status: 200, body: file_fixture('cocoapods/master.atom') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 19
    assert_equal recently_updated_package_names.last, 'VerifaiNFC'
  end

  test 'package_metadata' do
    stub_request(:get, "https://cdn.cocoapods.org/all_pods_versions_1_3_5.txt")
      .to_return({ status: 200, body: file_fixture('cocoapods/all_pods_versions_1_3_5.txt') })
    stub_request(:get, "https://cdn.cocoapods.org/Specs/1/3/5/Foo/1.1.3/Foo.podspec.json")
      .to_return({ status: 200, body: file_fixture('cocoapods/Foo.podspec.json') })
    package_metadata = @ecosystem.package_metadata('Foo')
    
    assert_equal package_metadata[:name], "Foo"
    assert_equal package_metadata[:description], "This is a iOS framework containing both objective c and swift code"
    assert_equal package_metadata[:homepage], "https://github.com/deepesh259nitk/mixedFramework"
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal package_metadata[:repository_url], "https://github.com/deepesh259nitk/mixedFramework"
    assert_nil package_metadata[:keywords_array]
  end

  test 'repository_url falls back to homepage when source.git is missing' do
    pkg = {
      "name" => "Foo",
      "homepage" => "https://github.com/foo/bar",
      "source" => { "http" => "https://example.com/foo.zip" },
    }
    mapped = @ecosystem.map_package_metadata(pkg)

    assert_equal "https://github.com/foo/bar", mapped[:repository_url]
  end

  test 'package_metadata returns false for deprecated pod with no name' do
    stub_request(:get, "https://cdn.cocoapods.org/all_pods_versions_6_c_e.txt")
      .to_return({ status: 200, body: "EmplateSDK/4.0.0\n" })
    stub_request(:get, "https://cdn.cocoapods.org/Specs/6/c/e/EmplateSDK/4.0.0/EmplateSDK.podspec.json")
      .to_return({ status: 200, body: '{"deprecated":true,"platforms":{"osx":null,"ios":null,"tvos":null,"watchos":null}}' })
    package_metadata = @ecosystem.package_metadata('EmplateSDK')

    assert_equal false, package_metadata
  end

  test 'versions_metadata' do
    stub_request(:get, "https://cdn.cocoapods.org/all_pods_versions_1_3_5.txt")
      .to_return({ status: 200, body: file_fixture('cocoapods/all_pods_versions_1_3_5.txt') })
    stub_request(:get, "https://cdn.cocoapods.org/Specs/1/3/5/Foo/1.1.3/Foo.podspec.json")
      .to_return({ status: 200, body: file_fixture('cocoapods/Foo.podspec.json') })
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/deepesh259nitk/mixedFramework")
      .to_return({ status: 200, body: file_fixture('cocoapods/lookup?url=https:%2F%2Fgithub.com%2Fdeepesh259nitk%2FmixedFramework') })
    stub_request(:get, "http://repos.ecosyste.ms/api/v1/hosts/GitHub/repositories/deepesh259nitk%2FmixedFramework/tags")
      .to_return({ status: 200, body: file_fixture('cocoapods/tags') })
    package_metadata = @ecosystem.package_metadata('Foo')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [
      {:number=>"1.0.7", :published_at=>"2019-01-01T11:52:18.000Z", :metadata=>{:sha=>"fc91bdd33fa5019c4b9a0d0bbe359816872cd89c", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.0.7"}},
      {:number=>"1.0.9", :published_at=>"2019-01-01T16:11:06.000Z", :metadata=>{:sha=>"a5aea9dcf72c45296f1020d8891a7c362b49c569", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.0.9"}},
      {:number=>"1.1.0", :published_at=>"2019-01-01T16:56:44.000Z", :metadata=>{:sha=>"1ab67a89f60dae5b56f134b08d0192c17ebdf8f4", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.1.0"}},
      {:number=>"1.1.1", :published_at=>"2019-01-01T17:02:22.000Z", :metadata=>{:sha=>"1c6ba692e25c75932968a9552286cba67bd21b41", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.1.1"}},
      {:number=>"1.1.2", :published_at=>"2019-01-01T21:06:08.000Z", :metadata=>{:sha=>"1b330eee5aa6ce9077334d3c1ef7f08400ae953e", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.1.2"}},
      {:number=>"1.1.3", :published_at=>"2019-01-01T21:09:03.000Z", :metadata=>{:sha=>"aff76a1365d68a6ef10bcf647a29c53c414c9f2a", :download_url=>"https://codeload.github.com/deepesh259nitk/mixedFramework/tar.gz/1.1.3"}}
    ]
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://cdn.cocoapods.org/all_pods_versions_1_3_5.txt")
      .to_return({ status: 200, body: file_fixture('cocoapods/all_pods_versions_1_3_5.txt') })
    stub_request(:get, "https://cdn.cocoapods.org/Specs/1/3/5/Foo/1.1.3/Foo.podspec.json")
      .to_return({ status: 200, body: file_fixture('cocoapods/Foo.podspec.json') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('Foo')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The all_pods.txt should NOT have been fetched
    assert_not_requested(:get, "https://cdn.cocoapods.org/all_pods.txt")
    # The registry page should NOT have been hit
    assert_not_requested(:head, "https://cocoapods.org/pods/Foo")
  end

  test 'follows default pod references and deduplicates shared platform dependencies' do
    analytics = { dependencies: { 'FirebaseAnalytics' => ['~> 12.19.0'] } }
    dependencies = pod_dependencies('Firebase', '12.19.3', default_subspecs: 'Core', subspecs: [
      { name: 'Core', dependencies: { 'Firebase/CoreOnly' => [] }, ios: analytics, osx: analytics },
      { name: 'CoreOnly', dependencies: { 'FirebaseCore' => ['~> 12.19.3'] } },
      { name: 'Auth', dependencies: { 'FirebaseAuth' => [] } }
    ])

    assert_equal [['FirebaseAnalytics', '~> 12.19.0'], ['FirebaseCore', '~> 12.19.3']],
                 dependencies.pluck(:package_name, :requirements).sort
  end

  test 'nested defaults inherit parent dependencies and preserve external subspec names' do
    dependencies = pod_dependencies('Client', '1.0', default_subspec: 'UI/Core',
      dependencies: { 'Logger' => [] }, subspecs: [
        { name: 'UI', dependencies: { 'Moya/RxSwift' => ['~> 15'] }, subspecs: [
          { name: 'Core', dependencies: { 'Client/UI/Core' => [], 'RxSwift' => ['~> 6'] } },
          { name: 'Extra', dependencies: { 'Optional' => [] } }
        ] }
      ])

    assert_equal %w[Logger Moya/RxSwift RxSwift], dependencies.pluck(:package_name).sort
  end

  test 'selects all library subspecs unless defaults are disabled' do
    children = [{ name: 'A', dependencies: { 'One' => [] } }, { name: 'B', dependencies: { 'Two' => [] } }]
    assert_equal %w[One Two], pod_dependencies('Kit', '1.0', subspecs: children).pluck(:package_name)
    assert_empty pod_dependencies('Kit', '2.0', subspecs: children, default_subspecs: 'none')
  end

  test 'a missing podspec skips retries but a CDN failure is retryable' do
    stub_request(:get, "https://cdn.cocoapods.org/Specs/2/2/2/AppNetworkManager/1.0.0/AppNetworkManager.podspec.json")
      .to_return({ status: 404 }, { status: 503 })
    assert_empty @ecosystem.dependencies_metadata('AppNetworkManager', '1.0.0', nil)
    assert_raises(Ecosystem::Base::DependenciesUnavailable) do
      @ecosystem.dependencies_metadata('AppNetworkManager', '1.0.0', nil)
    end
  end

  test 'legacy test specs and malformed entries do not affect runtime dependencies' do
    deps = pod_dependencies('Kit', '1.0', ios: [], subspecs: [
      nil, { name: 'Tests', test_type: 'unit', dependencies: { 'Quick' => [] } },
      { name: 'Core', dependencies: { 'Broken' => [false], 'Logger' => '~> 2' } }
    ])
    assert_equal [['Logger', '~> 2']], deps.pluck(:package_name, :requirements)
  end

  test 'keeps distinct requirements across platforms without counting identical ones twice' do
    deps = pod_dependencies('Kit', '1.0', ios: { dependencies: { 'Logger' => ['~> 2'] } },
      tvos: { dependencies: { 'Logger' => ['~> 2'] } }, osx: { dependencies: { 'Logger' => ['~> 1'] } })
    assert_equal ['~> 1', '~> 2'], deps.pluck(:requirements).sort
  end

  def pod_dependencies(name, version, **fields)
    prefix = Digest::MD5.hexdigest(name)[0..2].chars.join('/')
    stub_request(:get, "https://cdn.cocoapods.org/Specs/#{prefix}/#{name}/#{version}/#{name}.podspec.json")
      .to_return(body: fields.merge(name: name, version: version).to_json)
    @ecosystem.dependencies_metadata(name, version, nil)
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://cdn.cocoapods.org/Specs/2/2/2/AppNetworkManager/1.0.0/AppNetworkManager.podspec.json")
      .to_return({ status: 200, body: file_fixture('cocoapods/AppNetworkManager.podspec.json') })
    
    dependencies_metadata = @ecosystem.dependencies_metadata('AppNetworkManager', '1.0.0', {})
    
    assert_equal dependencies_metadata, [
      {:package_name=>"HandyJSON", :requirements=>"~> 5.0.0", :kind=>"runtime", :ecosystem=>"cocoapods"},
      {:package_name=>"Moya/RxSwift", :requirements=>"~> 13.0.1", :kind=>"runtime", :ecosystem=>"cocoapods"},
      {:package_name=>"RxSwift", :requirements=>"~>4.5.0", :kind=>"runtime", :ecosystem=>"cocoapods"},
      {:package_name=>"RxCocoa", :requirements=>"~>4.5.0", :kind=>"runtime", :ecosystem=>"cocoapods"}
    ]
  end
end
