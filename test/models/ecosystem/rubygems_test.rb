require "test_helper"

class RubygemsTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    @ecosystem = Ecosystem::Rubygems.new(@registry)
    @package = Package.new(ecosystem: 'rubygems', name: 'nokogiri')
    @version = @package.versions.build(number: '1.13.6')
    @maintainer = @registry.maintainers.build(login: 'foo')
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://rubygems.org/gems/nokogiri'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://rubygems.org/gems/nokogiri/versions/1.13.6'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://rubygems.org/downloads/nokogiri-1.13.6.gem'
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, 'http://www.rubydoc.info/gems/nokogiri/'
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, 'http://www.rubydoc.info/gems/nokogiri/1.13.6'
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'gem install nokogiri -s https://rubygems.org'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'gem install nokogiri -s https://rubygems.org -v 1.13.6'
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:gem/nokogiri'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:gem/nokogiri@1.13.6'
    assert Purl.parse(purl)
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://rubygems.org/api/v1/versions/nokogiri.json"
  end

  test 'all_package_names' do
    stub_request(:get, "https://rubygems.org/specs.4.8.gz")
      .to_return({ status: 200, body: file_fixture('rubygems/specs.4.8.gz') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 168761
    assert_equal all_package_names.last, 'zzzzzz'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://rubygems.org/api/v1/activity/just_updated.json")
      .to_return({ status: 200, body: file_fixture('rubygems/just_updated.json') })
    stub_request(:get, "https://rubygems.org/api/v1/activity/latest.json")
      .to_return({ status: 200, body: file_fixture('rubygems/latest.json') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 84
    assert_equal recently_updated_package_names.last, 'reparse'
  end
  
  test 'package_metadata' do
    stub_request(:get, "https://rubygems.org/api/v1/gems/nokogiri.json")
      .to_return({ status: 200, body: file_fixture('rubygems/nokogiri.json') })
    package_metadata = @ecosystem.package_metadata('nokogiri')

    assert_equal package_metadata, {
      :name=>"nokogiri", 
      :description=>"Nokogiri (鋸) makes it easy and painless to work with XML and HTML from Ruby. It provides a\nsensible, easy-to-understand API for reading, writing, modifying, and querying documents. It is\nfast and standards-compliant by relying on native parsers like libxml2 (C) and xerces (Java).\n", 
      :homepage=>"https://nokogiri.org",
      :licenses=>"MIT",
      :repository_url=>"https://github.com/sparklemotion/nokogiri",
      :downloads=>509098464, 
      :downloads_period=>"total",
      :metadata=>{"funding"=>nil}
    }
  end

  test 'versions_metadata' do
    stub_request(:get, "https://rubygems.org/api/v1/versions/nokogiri.json")
      .to_return({ status: 200, body: file_fixture('rubygems/nokogiri-versions.json') })
    versions_metadata = @ecosystem.versions_metadata({name: 'nokogiri'})

    assert_equal versions_metadata.first, {number: "1.13.6", published_at: "2022-05-08T14:34:51.113Z", licenses: "MIT", integrity: "sha256-b1512fdc0aba446e1ee30de3e0671518eb363e75fab53486e99e8891d44b8587", metadata: {platform: "ruby", downloads: 13099, rubygems_version: ">= 0", ruby_version: ">= 2.6.0", requirements: [], prerelease: false, authors: "Mike Dalessio, Aaron Patterson, Yoko Harada, Akinori MUSHA, John Shahid, Karol Bucek, Sam Ruby, Craig Barnes, Stephen Checkoway, Lars Kanis, Sergio Arbeo, Timothy Elliott, Nobuyoshi Nakada", spec_sha: nil, "homepage_uri" => "https://nokogiri.org", "changelog_uri" => "https://nokogiri.org/CHANGELOG.html", "bug_tracker_uri" => "https://github.com/sparklemotion/nokogiri/issues", "source_code_uri" => "https://github.com/sparklemotion/nokogiri", "documentation_uri" => "https://nokogiri.org/rdoc/index.html", "rubygems_mfa_required" => "true"}}
    assert_equal versions_metadata.second, {number: "1.13.6-x86_64-linux", published_at: "2022-05-08T14:34:45.502Z", licenses: "MIT", integrity: "sha256-3fa37b0c3b5744af45f9da3e4ae9cbd89480b35e12ae36b5e87a0452e0b38335", metadata: {platform: "x86_64-linux", downloads: 366367, rubygems_version: ">= 0", ruby_version: ">= 2.6, < 3.2.dev", requirements: [], prerelease: false, authors: "Mike Dalessio, Aaron Patterson, Yoko Harada, Akinori MUSHA, John Shahid, Karol Bucek, Sam Ruby, Craig Barnes, Stephen Checkoway, Lars Kanis, Sergio Arbeo, Timothy Elliott, Nobuyoshi Nakada", spec_sha: nil, "homepage_uri" => "https://nokogiri.org", "changelog_uri" => "https://nokogiri.org/CHANGELOG.html", "bug_tracker_uri" => "https://github.com/sparklemotion/nokogiri/issues", "source_code_uri" => "https://github.com/sparklemotion/nokogiri", "documentation_uri" => "https://nokogiri.org/rdoc/index.html", "rubygems_mfa_required" => "true"}}
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://rubygems.org/api/v2/rubygems/nokogiri/versions/0.3.0.json?platform=ruby")
      .to_return({ status: 200, body: file_fixture('rubygems/0.3.0.json') })
    dependencies_metadata = @ecosystem.dependencies_metadata('nokogiri', '0.3.0', nil)
    
    assert_equal dependencies_metadata, [
      {:package_name=>"hoe", :requirements=>">= 1.7.0", :kind=>"Development", :ecosystem=>"rubygems"},
      {:package_name=>"minitest", :requirements=>"< 5.0, >= 4.2", :kind=>"Development", :ecosystem=>"rubygems"}
    ]
  end

  test 'maintainer_url' do 
    assert_equal @ecosystem.maintainer_url(@maintainer), 'https://rubygems.org/profiles/foo'
  end

  test 'versions_metadata stores changelog_uri in metadata' do
    stub_request(:get, "https://rubygems.org/api/v1/versions/nokogiri.json")
      .to_return({ status: 200, body: file_fixture('rubygems/nokogiri-versions.json') })
    versions_metadata = @ecosystem.versions_metadata({name: 'nokogiri'})

    first_version = versions_metadata.first
    assert_equal first_version[:metadata]["changelog_uri"], "https://nokogiri.org/CHANGELOG.html"
    assert_equal first_version[:metadata]["homepage_uri"], "https://nokogiri.org"
    assert_equal first_version[:metadata]["source_code_uri"], "https://github.com/sparklemotion/nokogiri"
    assert_not_includes first_version.keys, "changelog_uri"
    assert_not_includes first_version.keys, "homepage_uri"
  end

  test 'purl with non-default registry includes repository_url' do
    gem_coop_registry = Registry.new(name: 'gem.coop', url: 'https://gem.coop', ecosystem: 'rubygems', default: false)
    gem_coop_ecosystem = Ecosystem::Rubygems.new(gem_coop_registry)
    package = Package.new(ecosystem: 'rubygems', name: 'rails')

    purl = gem_coop_ecosystem.purl(package)
    assert_equal purl, 'pkg:gem/rails?repository_url=https://gem.coop'
    assert Purl.parse(purl)
  end

  test 'purl with non-default registry and version includes repository_url' do
    gem_coop_registry = Registry.new(name: 'gem.coop', url: 'https://gem.coop', ecosystem: 'rubygems', default: false)
    gem_coop_ecosystem = Ecosystem::Rubygems.new(gem_coop_registry)
    package = Package.new(ecosystem: 'rubygems', name: 'rails')
    version = Version.new(number: '7.0.0')

    purl = gem_coop_ecosystem.purl(package, version)
    assert_equal purl, 'pkg:gem/rails@7.0.0?repository_url=https://gem.coop'
    assert Purl.parse(purl)
  end

  test 'purl with default registry does not include repository_url' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:gem/nokogiri'
    assert Purl.parse(purl)
  end

  test 'purl with default registry and version does not include repository_url' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:gem/nokogiri@1.13.6'
    assert Purl.parse(purl)
  end

  test 'map_package_metadata handles integer responses' do
    result = @ecosystem.map_package_metadata(404)
    assert_equal false, result
  end

  test 'map_package_metadata handles string responses' do
    result = @ecosystem.map_package_metadata("Not Found")
    assert_equal false, result
  end

  test 'map_package_metadata handles nil' do
    result = @ecosystem.map_package_metadata(nil)
    assert_equal false, result
  end

  test 'map_package_metadata handles empty hash' do
    result = @ecosystem.map_package_metadata({})
    assert_equal false, result
  end

  test 'map_package_metadata handles hash without name' do
    result = @ecosystem.map_package_metadata({"info" => "some description"})
    assert_equal false, result
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://rubygems.org/api/v1/gems/nokogiri.json")
      .to_return({ status: 200, body: file_fixture('rubygems/nokogiri.json') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('nokogiri')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The gems API should only have been called once (for the initial fetch)
    assert_requested(:get, "https://rubygems.org/api/v1/gems/nokogiri.json", times: 1)
    # The versions endpoint should NOT have been called
    assert_not_requested(:get, "https://rubygems.org/api/v1/versions/nokogiri.json")
  end

  test 'check_status returns removed when package not found' do
    stub_request(:get, "https://rubygems.org/api/v1/gems/nonexistent.json")
      .to_return({ status: 404 })
    stub_request(:get, "https://rubygems.org/api/v1/versions/nonexistent.json")
      .to_return({ status: 404 })

    @package = Package.new(ecosystem: 'rubygems', name: 'nonexistent')
    @ecosystem.package_metadata('nonexistent')

    status = @ecosystem.check_status(@package)
    assert_equal 'removed', status
  end
end
