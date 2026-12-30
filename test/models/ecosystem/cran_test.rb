require "test_helper"

class CranTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'cran.r-project.org', url: 'https://cran.r-project.org', ecosystem: 'cran')
    @ecosystem = Ecosystem::Cran.new(@registry)
    @package = Package.new(ecosystem: @registry.ecosystem, name: 'pack')
    @version = @package.versions.build(number: '0.1-1')
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://cran.r-project.org/package=pack'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://cran.r-project.org/package=pack'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://cran.r-project.org/src/contrib/pack_0.1-1.tar.gz'
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "http://cran.r-project.org/web/packages/pack/pack.pdf"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "http://cran.r-project.org/web/packages/pack/pack.pdf"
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
    assert_equal check_status_url, "https://cran.r-project.org/package=pack"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:cran/pack'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:cran/pack@0.1-1'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://cran.r-project.org/web/packages/available_packages_by_date.html")
      .to_return({ status: 200, body: file_fixture('cran/available_packages_by_date.html') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 19022
    assert_equal all_package_names.last, 'pack'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://cran.r-project.org/web/packages/available_packages_by_date.html")
      .to_return({ status: 200, body: file_fixture('cran/available_packages_by_date.html') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 100
    assert_equal recently_updated_package_names.last, 'beyondWhittle'
  end

  test 'package_metadata' do
    stub_request(:get, "https://cran.r-project.org/web/packages/pack/index.html")
      .to_return({ status: 200, body: file_fixture('cran/index.html') })
    stub_request(:get, "https://cranlogs.r-pkg.org/downloads/total/last-month/pack")
      .to_return({ status: 200, body: file_fixture('cran/pack') })
    package_metadata = @ecosystem.package_metadata('pack')
    
    assert_equal package_metadata[:name], "pack"
    assert_equal package_metadata[:description], "Convert values to/from raw vectors"
    assert_nil package_metadata[:homepage]
    assert_equal package_metadata[:licenses], "GPL-3"
    assert_equal package_metadata[:repository_url], ""
    assert_nil package_metadata[:keywords_array]
  end

  test 'repository_url falls back to BugReports when URL has no forge' do
    stub_request(:get, "https://cran.r-project.org/web/packages/knitr/index.html")
      .to_return({ status: 200, body: file_fixture('cran/knitr.html') })
    stub_request(:get, "https://cranlogs.r-pkg.org/downloads/total/last-month/knitr")
      .to_return({ status: 200, body: file_fixture('cran/knitr_downloads') })
    package_metadata = @ecosystem.package_metadata('knitr')

    assert_equal package_metadata[:homepage], "https://yihui.org/knitr/"
    assert_equal package_metadata[:repository_url], "https://github.com/yihui/knitr"
  end

  test 'repository_url scans all URL entries' do
    properties = {
      "URL:" => "https://www.rcpp.org,\nhttps://dirk.eddelbuettel.com/code/rcpp.html,\nhttps://github.com/RcppCore/Rcpp",
      "BugReports:" => "https://github.com/RcppCore/Rcpp/issues",
    }
    html = Nokogiri::HTML("<h2>Rcpp: Seamless R and C++ Integration</h2>")
    @ecosystem.stubs(:downloads).returns(nil)
    mapped = @ecosystem.map_package_metadata(name: 'Rcpp', html: html, properties: properties)

    assert_equal mapped[:homepage], "https://www.rcpp.org"
    assert_equal mapped[:repository_url], "https://github.com/RcppCore/Rcpp"
  end

  test 'versions_metadata' do
    stub_request(:get, "https://cran.r-project.org/web/packages/pack/index.html")
      .to_return({ status: 200, body: file_fixture('cran/index.html') })
    stub_request(:get, "https://cranlogs.r-pkg.org/downloads/total/last-month/pack")
      .to_return({ status: 200, body: file_fixture('cran/pack') })
    stub_request(:get, "https://cran.r-project.org/src/contrib/Archive/pack/")
      .to_return({ status: 200, body: file_fixture('cran/archives.html') })
      
    package_metadata = @ecosystem.package_metadata('pack')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [
      {:number=>"0.1-1", :published_at=>"2008-09-08"},
      {:number=>"0.1", :published_at=>"2008-08-17 10:31"}
    ]
  end

  test 'dependencies_metadata' do
    stub_request(:get, "https://cran.r-project.org/src/contrib/AssetAllocation_0.1.0.tar.gz")
      .to_return({ status: 200, body: file_fixture('cran/AssetAllocation_0.1.0.tar.gz') })
    dependencies_metadata = @ecosystem.dependencies_metadata('AssetAllocation', '0.1.0', nil)

    assert_equal dependencies_metadata, [
      {:package_name=>"R", :requirements=>">= 2.10", :kind=>"depends", :ecosystem=>"cran"},
      {:package_name=>"PerformanceAnalytics", :requirements=>"*", :kind=>"imports", :ecosystem=>"cran"},
      {:package_name=>"quantmod", :requirements=>"*", :kind=>"imports", :ecosystem=>"cran"},
      {:package_name=>"xts", :requirements=>"*", :kind=>"imports", :ecosystem=>"cran"},
      {:package_name=>"zoo", :requirements=>"*", :kind=>"imports", :ecosystem=>"cran"},
      {:package_name=>"knitr", :requirements=>"*", :kind=>"suggests", :ecosystem=>"cran"},
      {:package_name=>"rmarkdown", :requirements=>"*", :kind=>"suggests", :ecosystem=>"cran"},
      {:package_name=>"testthat", :requirements=>">= 3.0.0", :kind=>"suggests", :ecosystem=>"cran"}
    ]
  end

  test 'dependency downloads respect rate limits without switching to the archive' do
    stub_request(:get, "https://cran.r-project.org/src/contrib/pack_0.1-1.tar.gz")
      .to_return(status: 429, headers: { "Retry-After" => "900" })

    error = assert_raises(Ecosystem::Base::DependenciesUnavailable) do
      @ecosystem.dependencies_metadata("pack", "0.1-1", nil)
    end
    assert_in_delta 900, error.retry_after, 1
  end

  test 'unpublished and truncated tarballs can be retried' do
    stub_request(:get, "https://cran.r-project.org/src/contrib/pack_0.1-1.tar.gz")
      .to_return({ status: 404 }, { body: "incomplete" })
    stub_request(:get, "https://cran.r-project.org/src/contrib/Archive/pack/pack_0.1-1.tar.gz")
      .to_return(status: 404)

    2.times do
      assert_raises(Ecosystem::Base::DependenciesUnavailable) do
        @ecosystem.dependencies_metadata("pack", "0.1-1", nil)
      end
    end
  end

  test 'dependencies_metadata for older versions' do
    stub_request(:get, "https://cran.r-project.org/src/contrib/ggroups_2.1.0.tar.gz").to_return({ status: 404 })
    stub_request(:get, "https://cran.r-project.org/src/contrib/Archive/ggroups/ggroups_2.1.0.tar.gz")
      .to_return({ status: 200, body: file_fixture('cran/ggroups_2.1.0.tar.gz') })

    dependencies_metadata = @ecosystem.dependencies_metadata('ggroups', '2.1.0', nil)

    assert_equal dependencies_metadata, [
      {:package_name=>"doParallel", :requirements=>">= 1.0.14", :kind=>"suggests", :ecosystem=>"cran"},
      {:package_name=>"foreach", :requirements=>">= 1.4.4", :kind=>"suggests", :ecosystem=>"cran"}
    ]
  end

  test 'dependencies_metadata leaves no files in /tmp' do
    stub_request(:get, "https://cran.r-project.org/src/contrib/AssetAllocation_0.1.0.tar.gz")
      .to_return({ status: 200, body: file_fixture('cran/AssetAllocation_0.1.0.tar.gz') })

    @ecosystem.dependencies_metadata('AssetAllocation', '0.1.0', nil)

    assert_empty Dir.glob('/tmp/AssetAllocation_0.1.0*')
  end

  test 'package_metadata rejects names that are not valid R package names' do
    ['ggplot2/index.html?x=;id;#', 'pack?x=1', '../pack', '1pack', 'pack name', "pack\nname", ''].each do |name|
      assert_equal false, @ecosystem.package_metadata(name), name.inspect
      assert_equal [], @ecosystem.dependencies_metadata(name, '0.1.0', nil), name.inspect
    end

    assert_not_requested :any, /.*/
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://cran.r-project.org/web/packages/pack/index.html")
      .to_return({ status: 200, body: file_fixture('cran/index.html') })
    stub_request(:get, "https://cranlogs.r-pkg.org/downloads/total/last-month/pack")
      .to_return({ status: 200, body: file_fixture('cran/pack') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('pack')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The index.html should only have been called once (for the initial fetch)
    assert_requested(:get, "https://cran.r-project.org/web/packages/pack/index.html", times: 1)
  end
end
