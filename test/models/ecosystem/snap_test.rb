require "test_helper"

class SnapTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'snapcraft.io', url: 'https://snapcraft.io', ecosystem: 'snap')
    @ecosystem = Ecosystem::Snap.new(@registry)
    @package = Package.new(ecosystem: 'snap', name: 'gimp')
    @version = @package.versions.build(number: '3.2.4', metadata: { 'download_url' => 'https://api.snapcraft.io/api/v1/snaps/download/KDHYbyuzZukmLhiogKiUksByRhXD2gYV_560.snap' })
  end

  test 'registry_url' do
    assert_equal 'https://snapcraft.io/gimp', @ecosystem.registry_url(@package)
  end

  test 'install_command' do
    assert_equal 'snap install gimp', @ecosystem.install_command(@package)
  end

  test 'install_command adds the flag classic and devmode snaps need' do
    assert_equal 'snap install code --classic', @ecosystem.install_command(Package.new(name: 'code', metadata: { 'confinement' => 'classic' }))
    assert_equal 'snap install wip --channel=latest/edge --devmode', @ecosystem.install_command(Package.new(name: 'wip', metadata: { 'confinement' => 'devmode', 'channel' => 'latest/edge' }))
    assert_equal 'snap install gimp', @ecosystem.install_command(Package.new(name: 'gimp', metadata: { 'confinement' => 'strict' }))
  end

  test 'download_url' do
    assert_equal 'https://api.snapcraft.io/api/v1/snaps/download/KDHYbyuzZukmLhiogKiUksByRhXD2gYV_560.snap', @ecosystem.download_url(@package, @version)
    assert_nil @ecosystem.download_url(@package, nil)
  end

  test 'check_status_url' do
    assert_equal 'https://api.snapcraft.io/v2/snaps/info/gimp', @ecosystem.check_status_url(@package)
  end

  test 'purl' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal 'pkg:snap/gimp@3.2.4', purl
    assert Purl.parse(purl)
  end

  test 'all_package_names paginates the search index' do
    stub_search_index
    assert_equal %w[zoom-client spotify gimp jq], @ecosystem.all_package_names
  end

  test 'recently_updated_package_names sorted by last_updated' do
    stub_search_index
    assert_equal %w[gimp spotify zoom-client jq], @ecosystem.recently_updated_package_names
  end

  test 'recently_updated_package_names finds a release on the last page' do
    base = 'https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name,last_updated&confinement=strict,classic,devmode&size=250'
    1.upto(6) do |n|
      body = {
        '_embedded' => { 'clickindex:package' => [{ 'package_name' => "snap-#{n}", 'last_updated' => "2026-01-0#{n}T00:00:00+00:00" }] },
        '_links' => n < 6 ? { 'next' => { 'href' => "#{base}&page=#{n + 1}" } } : {}
      }
      stub_request(:get, "#{base}&page=#{n}").to_return(status: 200, body: body.to_json)
    end
    assert_equal %w[snap-6 snap-5 snap-4 snap-3 snap-2 snap-1], @ecosystem.recently_updated_package_names
  end

  test 'a stalled search page ends the poll after one request' do
    page = stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/api/v1/snaps/search\?}).to_timeout
    assert_empty @ecosystem.all_package_names
    assert_requested page, times: 1
  end

  test 'search index retries a failed page' do
    @ecosystem.stubs(:sleep)
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name,last_updated&confinement=strict,classic,devmode&size=250&page=1")
      .to_return(status: 200, body: file_fixture('snap/search_page1.json'))
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name%2Clast_updated&confinement=strict%2Cclassic%2Cdevmode&size=250&page=2")
      .to_return({ status: 504, body: '<html>504 Gateway Time-out</html>' },
                 { status: 200, body: file_fixture('snap/search_page2.json').read })
    assert_equal %w[zoom-client spotify gimp jq], @ecosystem.all_package_names
  end

  test 'package lists are empty when the search index errors' do
    @ecosystem.stubs(:sleep)
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name,last_updated&confinement=strict,classic,devmode&size=250&page=1")
      .to_return({ status: 504, body: '<html>504 Gateway Time-out</html>' })
    Rails.logger.expects(:warn).with(regexp_matches(/\ASnap package list unavailable: /)).twice
    assert_equal [], @ecosystem.all_package_names
    assert_equal [], @ecosystem.recently_updated_package_names
  end

  test 'package_metadata' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .with(headers: { 'Snap-Device-Series' => '16' })
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    pkg = @ecosystem.package_metadata('gimp')

    assert_equal 'gimp', pkg[:name]
    assert_equal 'High-end image creation and manipulation', pkg[:description]
    assert_equal 'https://www.gimp.org/', pkg[:homepage]
    assert_equal 'GPL-3.0+ AND LGPL-3.0+', pkg[:licenses]
    assert_equal 'https://gitlab.gnome.org/GNOME/gimp/', pkg[:repository_url]
    assert_equal ['art-and-design'], pkg[:keywords_array]
    assert_equal 'gimp', pkg[:namespace]
    assert_equal 'GNU Image Manipulation Program', pkg[:metadata][:title]
    assert_equal 'KDHYbyuzZukmLhiogKiUksByRhXD2gYV', pkg[:metadata][:snap_id]
    assert_equal 'strict', pkg[:metadata][:confinement]
    assert_equal 'verified', pkg[:metadata][:publisher]['validation']
  end

  test 'package_metadata returns false when not found' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/nope\?fields=})
      .to_return({ status: 404, body: '{"error-list":[{"code":"resource-not-found","message":"No snap named"}]}' })
    assert_equal false, @ecosystem.package_metadata('nope')
  end

  test 'sync_package raises when the store rate limits so the job retries' do
    @registry.save!
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 429, body: '{"error-list":[{"code":"too-many-requests","message":"Too many requests"}]}' })
    assert_raises(Ecosystem::Snap::RateLimited) { @registry.sync_package('gimp', force: true) }
    assert_nil @registry.packages.find_by(name: 'gimp')
  end

  test 'versions_metadata dedupes by version across architectures' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    pkg = @ecosystem.package_metadata('gimp')
    versions = @ecosystem.versions_metadata(pkg)

    assert_equal 2, versions.length
    v = versions.find { |x| x[:number] == '3.2.4' }
    assert_equal '2026-04-17T10:00:55.957455+00:00', v[:published_at]
    assert_equal 560, v[:metadata][:revision]
    assert_equal 'core24', v[:metadata][:base]
    assert_equal 'strict', v[:metadata][:confinement]
    assert_equal 147214336, v[:metadata][:size]
    assert_equal %w[amd64 arm64], v[:metadata][:architectures]
    assert_equal ['stable'], v[:metadata][:channels]
    assert_match(/\Asha3-384-/, v[:integrity])

    rc = versions.find { |x| x[:number] == '3.2.0-RC3' }
    assert_equal ['preview/stable'], rc[:metadata][:channels]
  end

  test 'dependencies_metadata records base snap and content default-providers' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    pkg = @ecosystem.package_metadata('gimp')
    deps = @ecosystem.dependencies_metadata('gimp', '3.2.4', pkg)

    assert_equal %w[core24 gtk-common-themes gnome-46-2404 mesa-2404], deps.map { |d| d[:package_name] }
    assert deps.all? { |d| d[:kind] == 'runtime' && d[:ecosystem] == 'snap' && d[:requirements] == '*' }
  end

  test 'dependencies_metadata only base when snap-yaml has no content plugs' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    pkg = @ecosystem.package_metadata('gimp')
    deps = @ecosystem.dependencies_metadata('gimp', '3.2.0-RC3', pkg)

    assert_equal %w[core24], deps.map { |d| d[:package_name] }
  end

  test 'dependencies_metadata skips the none base and strips slot suffixes' do
    yaml = <<~YAML
      name: demo
      plugs:
        icons:
          interface: content
          default-provider: gtk-common-themes:icon-themes
        themes:
          interface: content
          default-provider: gtk-common-themes
    YAML
    releases = [{ 'version' => '1.0', 'base' => 'none', 'snap-yaml' => yaml, 'channel' => { 'architecture' => 'amd64' } }]
    deps = @ecosystem.dependencies_metadata('demo', '1.0', { releases: releases })

    assert_equal %w[gtk-common-themes], deps.map { |d| d[:package_name] }
  end

  test 'content_default_providers tolerates missing or malformed yaml' do
    assert_equal [], @ecosystem.content_default_providers(nil)
    assert_equal [], @ecosystem.content_default_providers('')
    assert_equal [], @ecosystem.content_default_providers("name: jq\n")
    assert_equal [], @ecosystem.content_default_providers(": not yaml :")
  end

  test 'dependencies_metadata empty for unknown version' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    pkg = @ecosystem.package_metadata('gimp')
    assert_equal [], @ecosystem.dependencies_metadata('gimp', '0.0.1', pkg)
  end

  test 'maintainers_metadata' do
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    maintainers = @ecosystem.maintainers_metadata('gimp')

    assert_equal 1, maintainers.length
    assert_equal 'gimp', maintainers.first[:login]
    assert_equal 'GIMP team', maintainers.first[:name]
    assert_equal 'KnkwCsgcmmqa9phHCWgT9XUaUYIdGsGk', maintainers.first[:uuid]
    assert_equal 'https://snapcraft.io/publisher/gimp', maintainers.first[:url]
  end

  test 'check_status removed for 404' do
    stub_request(:get, "https://api.snapcraft.io/v2/snaps/info/gone")
      .with(headers: { 'Snap-Device-Series' => '16' })
      .to_return({ status: 404, body: '{"error-list":[{"code":"resource-not-found"}]}' })
    assert_equal 'removed', @ecosystem.check_status(Package.new(name: 'gone'))
  end

  test 'check_status nil for 200' do
    stub_request(:get, "https://api.snapcraft.io/v2/snaps/info/gimp")
      .with(headers: { 'Snap-Device-Series' => '16' })
      .to_return({ status: 200, body: file_fixture('snap/info_gimp.json') })
    assert_nil @ecosystem.check_status(@package)
  end

  test 'has_dependent_repos' do
    refute @ecosystem.has_dependent_repos?
  end

  test 'sync_package persists releases, dependencies and publisher' do
    @registry.save!
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp\?fields=})
      .with(headers: { 'Snap-Device-Series' => '16' })
      .to_return(status: 200, body: file_fixture('snap/info_gimp.json'))
    stub_request(:get, 'https://api.snapcraft.io/v2/snaps/info/gimp')
      .with(headers: { 'Snap-Device-Series' => '16' })
      .to_return(status: 200, body: file_fixture('snap/info_gimp.json'))

    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    assert_equal %w[3.2.0-RC3 3.2.4], package.versions.order(:number).pluck(:number)
    version = package.versions.find_by!(number: '3.2.4')
    assert_equal 'core24', version.metadata['base']
    assert_equal %w[amd64 arm64], version.metadata['architectures']
    assert_equal @version.metadata['download_url'], version.download_url
    assert_match(/\Asha3-384-/, version.integrity)
    assert_equal %w[core24 gnome-46-2404 gtk-common-themes mesa-2404],
                 version.dependencies.order(:package_name).pluck(:package_name)
    assert version.dependencies.all? { |d| d.kind == 'runtime' && d.ecosystem == 'snap' }
    assert_equal ['gimp'], package.maintainers.pluck(:login)

    Registry.find(@registry.id).sync_package('gimp', force: true)
    assert_equal 2, package.versions.count
    assert_equal 4, version.dependencies.count
  end

  test 'sync_package refreshes channels when a version is promoted' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    promoted = info.deep_dup
    promoted['channel-map'].each do |e|
      next unless e['version'] == '3.2.0-RC3'
      e['channel']['name'] = 'stable'
      e['revision'] += 100
    end
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return({ status: 200, body: info.to_json }, { status: 200, body: info.to_json },
                 { status: 200, body: promoted.to_json })

    @registry.sync_package('gimp', force: true)
    version = @registry.packages.find_by!(name: 'gimp').versions.find_by!(number: '3.2.0-RC3')
    assert_equal ['preview/stable'], version.metadata['channels']

    Registry.find(@registry.id).sync_package('gimp', force: true)
    version.reload
    assert_equal ['stable'], version.metadata['channels']
    assert_equal 654, version.metadata['revision']
  end

  test 'sync_package replaces dependencies when a version is rebuilt as a new revision' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    rebuilt = info.deep_dup
    rebuilt['channel-map'].reject! { |e| e['version'] == '3.2.0-RC3' }
    rebuilt['channel-map'].each do |e|
      e['revision'] += 100
      e['base'] = 'core26'
    end
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return({ status: 200, body: info.to_json }, { status: 200, body: info.to_json },
                 { status: 200, body: rebuilt.to_json })

    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    version = package.versions.find_by!(number: '3.2.4')
    assert_includes version.dependencies.pluck(:package_name), 'core24'

    Registry.find(@registry.id).sync_package('gimp', force: true)
    assert_equal %w[core26 gnome-46-2404 gtk-common-themes mesa-2404], version.dependencies.order(:package_name).pluck(:package_name)
    assert_equal %w[core24], package.versions.find_by!(number: '3.2.0-RC3').dependencies.pluck(:package_name)
  end

  test 'sync_package records classic confinement for the install command' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    info['channel-map'].each { |e| e['confinement'] = 'classic' }
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp}).to_return(status: 200, body: info.to_json)

    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    assert_equal 'snap install gimp --classic', @registry.ecosystem_instance.install_command(package)
  end

  test 'sync_package records the channel when a snap has no stable release' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    info['channel-map'].reject! { |e| e['version'] == '3.2.0-RC3' }
    info['channel-map'].each do |e|
      e['confinement'] = 'devmode'
      e['channel'].merge!('name' => 'edge', 'risk' => 'edge')
    end
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp}).to_return(status: 200, body: info.to_json)

    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    assert_equal 'snap install gimp --channel=latest/edge --devmode', @registry.ecosystem_instance.install_command(package)
  end

  test 'sync_package installs from the default track without a channel flag' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    info['default-track'] = 'preview'
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp}).to_return(status: 200, body: info.to_json)

    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    assert_nil package.metadata['channel']
    assert_equal 'snap install gimp', @registry.ecosystem_instance.install_command(package)
  end

  test 'sync_package keeps the old revision when replacing dependencies fails' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    rebuilt = info.deep_dup
    rebuilt['channel-map'].each do |e|
      e['revision'] += 100
      e['base'] = 'core26'
    end
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return({ status: 200, body: info.to_json }, { status: 200, body: info.to_json },
                 { status: 200, body: rebuilt.to_json })

    @registry.sync_package('gimp', force: true)
    version = @registry.packages.find_by!(name: 'gimp').versions.find_by!(number: '3.2.4')

    Dependency.stubs(:insert_all).raises(ActiveRecord::StatementInvalid)
    assert_raises(ActiveRecord::StatementInvalid) { Registry.find(@registry.id).sync_package('gimp', force: true) }
    Dependency.unstub(:insert_all)
    assert_equal 560, version.reload.metadata['revision']
    assert_includes version.dependencies.pluck(:package_name), 'core24'

    Registry.find(@registry.id).sync_package('gimp', force: true)
    assert_equal 660, version.reload.metadata['revision']
    assert_includes version.dependencies.pluck(:package_name), 'core26'
  end

  test 'sync_package marks a snap removed once the store stops serving it' do
    @registry.save!
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return(status: 200, body: file_fixture('snap/info_gimp.json'))
    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    package.update_columns(last_synced_at: 2.days.ago, last_status_checked_at: nil)
    synced_at = package.reload.last_synced_at

    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return(status: 404, body: '{"error-list":[{"code":"resource-not-found","message":"No snap named"}]}')
    Registry.find(@registry.id).sync_package('gimp', force: true)

    assert_equal 'removed', package.reload.status
    assert_equal synced_at, package.last_synced_at
    assert_operator package.last_status_checked_at, :>, 1.minute.ago
  end

  test 'sync by id checks a missing snap only once after the metadata request' do
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_sync_duration_ms' }
    Appsignal.expects(:add_distribution_value).with('registry_sync_duration_ms', anything,
                                                   { ecosystem: 'snap', source: 'by_id', outcome: 'missing_metadata' })
    @registry.save!
    package = @registry.packages.create!(name: 'gimp', ecosystem: 'snap', last_synced_at: 2.days.ago)
    url = 'https://api.snapcraft.io/v2/snaps/info/gimp'
    stub_request(:get, url).with(query: hash_including('fields' => Ecosystem::Snap::FIELDS))
      .to_return(status: 404, body: '{"error-list":[{"code":"resource-not-found"}]}')
    status = stub_request(:get, url).to_return({ status: 404 }, { status: 200 })

    SyncPackageByIdWorker.new.perform(@registry.id, package.id)

    assert_requested status, times: 1
    assert_equal 'removed', package.reload.status
  end

  test 'sync_package restores versions when a removed snap is served again' do
    @registry.save!
    found = { status: 200, body: file_fixture('snap/info_gimp.json').read }
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp}).to_return(found)
    @registry.sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')

    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return(status: 404, body: '{"error-list":[{"code":"resource-not-found","message":"No snap named"}]}')
    Registry.find(@registry.id).sync_package('gimp', force: true)
    assert_equal %w[removed], package.versions.distinct.pluck(:status)

    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp}).to_return(found)
    Registry.find(@registry.id).sync_package('gimp', force: true)
    assert_nil package.reload.status
    assert_equal [nil], package.versions.distinct.pluck(:status)
    assert_equal '3.2.4', package.latest_version&.number
  end

  test 'sync_package clears channels for versions no longer released' do
    @registry.save!
    info = JSON.parse(file_fixture('snap/info_gimp.json').read)
    superseded = info.deep_dup
    superseded['channel-map'].reject! { |e| e['version'] == '3.2.0-RC3' }
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/gimp})
      .to_return({ status: 200, body: info.to_json }, { status: 200, body: info.to_json },
                 { status: 200, body: superseded.to_json })

    @registry.sync_package('gimp', force: true)
    Registry.find(@registry.id).sync_package('gimp', force: true)
    package = @registry.packages.find_by!(name: 'gimp')
    assert_equal [], package.versions.find_by!(number: '3.2.0-RC3').metadata['channels']
    assert_equal ['stable'], package.versions.find_by!(number: '3.2.4').metadata['channels']
  end

  test 'check_status preserves persisted status on unsuccessful responses' do
    @registry.save!
    package = @registry.packages.create!(name: 'gimp', ecosystem: 'snap', status: 'removed')
    [429, 500, 503].each do |status|
      stub_request(:get, 'https://api.snapcraft.io/v2/snaps/info/gimp')
        .to_return(status: status)
      package.check_status
      assert_equal 'removed', package.reload.status
    end
  end

  test 'check_status preserves persisted status on network failures' do
    @registry.save!
    package = @registry.packages.create!(name: 'gimp', ecosystem: 'snap', status: 'removed')
    stub_request(:get, 'https://api.snapcraft.io/v2/snaps/info/gimp').to_timeout
    package.check_status
    assert_equal 'removed', package.reload.status
  end

  test 'recent syncs respect the configured registry budget' do
    @registry.rate_limit = 1
    @registry.save!
    stub_search_index
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, 'gimp', true], [@registry.id, 'spotify', true]])

    @registry.sync_recently_updated_packages_async(period: 2.seconds)
  end

  test 'recent sync spends spare budget on the longest unsynced packages' do
    @registry.rate_limit = 1
    @registry.save!
    stub_search_index
    @registry.packages.create!(name: 'older', ecosystem: 'snap', last_synced_at: 3.days.ago)
    @registry.packages.create!(name: 'oldest', ecosystem: 'snap', last_synced_at: 5.days.ago)
    @registry.packages.create!(name: 'old', ecosystem: 'snap', last_synced_at: 2.days.ago)
    @registry.packages.create!(name: 'fresh', ecosystem: 'snap', last_synced_at: 1.hour.ago)
    @registry.packages.create!(name: 'gone', ecosystem: 'snap', status: 'removed', last_synced_at: 9.days.ago)
    expected = %w[gimp spotify zoom-client jq oldest older].map { |name| [@registry.id, name, true] }
    SyncPackageWorker.expects(:perform_bulk).with(expected)

    @registry.sync_recently_updated_packages_async(period: 6.seconds)
  end

  test 'a failed import frees the next spare slot for another stale snap' do
    @registry.rate_limit = 1
    @registry.save!
    stub_search_index
    oldest = @registry.packages.create!(name: 'oldest', ecosystem: 'snap', last_synced_at: 5.days.ago)
    @registry.packages.create!(name: 'older', ecosystem: 'snap', last_synced_at: 3.days.ago)
    stub_request(:get, %r{\Ahttps://api\.snapcraft\.io/v2/snaps/info/oldest}).to_return(status: 503, body: '{}')

    SyncPackageWorker.new.perform(@registry.id, oldest.name, true)

    assert_nil oldest.reload.status
    assert_operator oldest.last_status_checked_at, :>, 1.minute.ago
    expected = %w[gimp spotify zoom-client jq older].map { |name| [@registry.id, name, true] }
    SyncPackageWorker.expects(:perform_bulk).with(expected)
    @registry.sync_recently_updated_packages_async(period: 5.seconds)
  end

  test 'recent sync still sweeps stale packages when the search index is down' do
    @registry.rate_limit = 1
    @registry.save!
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name,last_updated&confinement=strict,classic,devmode&size=250&page=1")
      .to_return({ status: 504, body: '<html>504 Gateway Time-out</html>' })
    @registry.packages.create!(name: 'old', ecosystem: 'snap', last_synced_at: 2.days.ago)
    Ecosystem::Snap.any_instance.stubs(:sleep)
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, 'old', true]])

    @registry.sync_recently_updated_packages_async
  end

  def stub_search_index
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name,last_updated&confinement=strict,classic,devmode&size=250&page=1")
      .to_return(status: 200, body: file_fixture('snap/search_page1.json'))
    stub_request(:get, "https://api.snapcraft.io/api/v1/snaps/search?scope=wide&arch=wide&fields=package_name%2Clast_updated&confinement=strict%2Cclassic%2Cdevmode&size=250&page=2")
      .to_return(status: 200, body: file_fixture('snap/search_page2.json'))
  end
end
