require "test_helper"

class ElpaTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'elpa.nongnu.org', url: 'https://elpa.nongnu.org/nongnu', ecosystem: 'elpa')
    @ecosystem = Ecosystem::Elpa.new(@registry)
    @package = Package.new(ecosystem: 'elpa', name: 'ample-theme')
    @version = @package.versions.build(number: '0.3.0')
  end

  test 'latest release compares all numeric components regardless of their count' do
    @package.registry = @registry
    [%w[1.9.9 2.0], %w[0.9.9 0.9.9.6], %w[1.9 1.10]].each do |older, newer|
      releases = [older, newer, "#{newer}-pre1"].map { |number| @package.versions.build(number: number) }
      assert_equal newer, @package.latest_version_from(releases).number
    end
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://elpa.nongnu.org/nongnu/ample-theme.html'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://elpa.nongnu.org/nongnu/ample-theme.html'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://elpa.nongnu.org/nongnu/ample-theme-0.3.0.tar'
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
    assert_equal install_command, 'M-x package-install RET ample-theme RET'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'M-x package-install RET ample-theme RET'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, 'https://elpa.nongnu.org/nongnu/ample-theme.html'
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:melpa/ample-theme'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:melpa/ample-theme@0.3.0'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu")
      .to_return({ status: 200, body: file_fixture('elpa/index.html') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 177
    assert_equal all_package_names.last, 'zig-mode'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu")
      .to_return({ status: 200, body: file_fixture('elpa/index.html') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 177
    assert_equal recently_updated_package_names.last, 'zig-mode'
  end

  test 'package_metadata' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu/ample-theme.html")
      .to_return({ status: 200, body: file_fixture('elpa/ample-theme.html') })
    package_metadata = @ecosystem.package_metadata('ample-theme')
    
    assert_equal package_metadata[:name], "ample-theme"
    assert_equal package_metadata[:description], "Calm Dark Theme for Emacs"
    assert_equal package_metadata[:homepage], "https://github.com/jordonbiondo/ample-theme"
    assert_nil package_metadata[:licenses]
    assert_equal package_metadata[:repository_url], "https://github.com/jordonbiondo/ample-theme"
    assert_nil package_metadata[:keywords_array]
  end

  test 'versions_metadata' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu/ample-theme.html")
      .to_return({ status: 200, body: file_fixture('elpa/ample-theme.html') })
    package_metadata = @ecosystem.package_metadata('ample-theme')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [
      {
        :number=>"0.3.0", 
        :published_at=>"2021-Oct-22"
      }
    ]
  end

  test 'GNU ELPA uses the archive version without the signature link' do
    registry = Registry.new(name: 'elpa.gnu.org', url: 'https://elpa.gnu.org/packages', ecosystem: 'elpa')
    ecosystem = Ecosystem::Elpa.new(registry)
    stub_request(:get, "https://elpa.gnu.org/packages/company.html")
      .to_return({ status: 200, body: file_fixture('elpa/company.html') })

    metadata = ecosystem.package_metadata('company')
    version = ecosystem.versions_metadata(metadata).first
    assert_equal '1.3.1', version[:number]
    assert_equal '2026-Nov-28', version[:published_at]
    download_url = ecosystem.download_url(Package.new(name: 'company'), version[:number])
    assert_equal 'https://elpa.gnu.org/packages/company-1.3.1.tar', download_url
    assert_equal 'http://company-mode.github.io/', metadata[:homepage]
    assert_equal '', metadata[:repository_url]
  end

  test 'an unversioned ELPA archive does not create a release' do
    registry = Registry.new(name: 'elpa.gnu.org', url: 'https://elpa.gnu.org/packages', ecosystem: 'elpa')
    ecosystem = Ecosystem::Elpa.new(registry)
    stub_request(:get, 'https://elpa.gnu.org/packages/avy.html').to_return(body: file_fixture('elpa/avy.html'))
    stub_request(:get, 'https://elpa.gnu.org/packages/archive-contents')
      .to_return(body: "(1\n (avy . [(0 5 0) nil \"Jump\" tar nil]))")

    assert_empty ecosystem.versions_metadata(ecosystem.package_metadata('avy'))
  end

  test 'single files skip legacy rows and reject conflicting version headers' do
    base = 'https://elpa.gnu.org/packages'
    ecosystem = Ecosystem::Elpa.new(Registry.new(url: base, ecosystem: 'elpa'))
    stub_request(:get, "#{base}/archive-contents")
      .to_return(body: "(1\n (diffview . [(1 0) nil \"View diffs\" single nil]))")
    metadata = { name: 'diffview', page: Nokogiri::HTML('<dl><dt>Latest</dt><dd>diffview.tar</dd></dl>') }
    assert_empty ecosystem.versions_metadata(metadata, ['1.0.el'])
    stub_request(:get, "#{base}/diffview-1.0.el")
      .to_return(headers: { 'Last-Modified' => 'Thu, 04 Aug 2016 09:03:40 GMT' }, body: ';; Version: 0.9')
    assert_empty ecosystem.versions_metadata(metadata)
  end

  test 'sync imports a single file when the archive dependency list wraps' do
    base = 'https://elpa.gnu.org/packages'
    registry = Registry.create!(name: 'elpa.gnu.org', url: base, ecosystem: 'elpa')
    stub_request(:get, "#{base}/diffview.html").to_return(body: <<~HTML)
      <dl><dt>Latest</dt>
      <dd>diffview.tar (.sig), 2026-Sep-20, ??KiB</dd></dl>
    HTML
    stub_request(:get, "#{base}/archive-contents").to_return(body: <<~INDEX)
      (1
       (diffview
        . [(1 0)
           ((emacs (24 1)) (cl-lib (0 5)))
           "View diffs" single
           ((:keywords "diff"))]))
    INDEX
    file = stub_request(:get, "#{base}/diffview-1.0.el")
      .to_return(headers: { 'Last-Modified' => 'Thu, 04 Aug 2016 09:03:40 GMT' }, body: ';; Version: 1.0')

    package = registry.sync_package('diffview')
    version = package.reload.versions.sole
    assert_equal '1.0', version.number
    assert_equal Time.utc(2016, 8, 4, 9, 3, 40), version.published_at
    assert_equal "#{base}/diffview-1.0.el", version.download_url
    assert_equal version.download_url, package.download_url
    registry.sync_package('diffview', force: true)
    assert_requested file, times: 1
  end

  test 'NonGNU ELPA reads both maintainers and the website that follows them' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu/magit.html")
      .to_return({ status: 200, body: file_fixture('elpa/magit.html') })

    metadata = @ecosystem.package_metadata('magit')
    assert_equal [
      { uuid: 'alex@example.org', name: 'Alex Example', email: 'alex@example.org' },
      { uuid: 'sam@example.org', name: 'Sam Example', email: 'sam@example.org' }
    ], @ecosystem.maintainers_metadata('magit')
    assert_equal 'A Git porcelain inside Emacs', metadata[:description]
    assert_equal 'https://github.com/magit/magit', metadata[:homepage]
    assert_equal 'https://github.com/magit/magit', metadata[:repository_url]
    assert_equal [{ number: '4.7.2', published_at: '2026-Nov-08' }], @ecosystem.versions_metadata(metadata)
    assert_requested(:get, "https://elpa.nongnu.org/nongnu/magit.html", times: 1)
  end

  test 'maintainers_metadata preserves commas in names alongside address-only contacts' do
    html = <<~HTML
      <dl>
        <dt>Maintainer</dt>
        <dd>team@example.org,other@example.org, Doe,John &lt;john@example.org&gt;</dd>
        <dd>Smith, Alex &lt;alex@example.org&gt;</dd>
      </dl>
    HTML
    stub_request(:get, 'https://elpa.nongnu.org/nongnu/example.html').to_return(body: html)

    assert_equal ['team@example.org', 'other@example.org', 'Doe,John', 'Smith, Alex'],
      @ecosystem.maintainers_metadata('example').pluck(:name)
  end

  test 'maintainers_metadata keeps addresses without names and skips invalid entries' do
    html = <<~HTML
      <dl>
        <dt>Maintainer</dt>
        <dd>Alex Example &lt;alex@example.org&gt;, team@example.org</dd>
        <dd>Unknown,&lt; list@example.org &gt;</dd>
      </dl>
    HTML
    stub_request(:get, "https://elpa.nongnu.org/nongnu/example.html")
      .to_return({ status: 200, body: html })

    assert_equal [
      { uuid: 'alex@example.org', name: 'Alex Example', email: 'alex@example.org' },
      { uuid: 'team@example.org', name: 'team@example.org', email: 'team@example.org' },
      { uuid: 'list@example.org', name: 'list@example.org', email: 'list@example.org' }
    ], @ecosystem.maintainers_metadata('example')
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_request(:get, "https://elpa.nongnu.org/nongnu/ample-theme.html")
      .to_return({ status: 200, body: file_fixture('elpa/ample-theme.html') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('ample-theme')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The HTML page should only have been fetched once (for the initial fetch)
    assert_requested(:get, "https://elpa.nongnu.org/nongnu/ample-theme.html", times: 1)
    # The HEAD request should NOT have been made
    assert_not_requested(:head, "https://elpa.nongnu.org/nongnu/ample-theme.html")
  end

  test 'dependencies_metadata' do
    dependencies_metadata = @ecosystem.dependencies_metadata('ample-theme', '0.3.0', nil)

    assert_equal dependencies_metadata, []
  end
end
