require "test_helper"

class DebUpstreamRepositoryTest < ActiveSupport::TestCase
  LOOKUP = 'https://repos.ecosyste.ms/api/v1/repositories/lookup'
  UPSTREAM_METADATA = <<~YAML
    Bug-Database: https://github.com/rack/rack/issues
    Repository: https://github.com/rack/rack.git
    Repository-Browse: https://github.com/rack/rack
  YAML

  COPYRIGHT = <<~TEXT
    Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
    Upstream-Name: rack
    Source: https://github.com/rack/rack

    Files: *
    Copyright: 2007-2021 Leah Neukirchen
    Source: https://example.com/not-the-header
  TEXT

  setup do
    @registry = Registry.create!(name: 'debian-13', version: '13', url: 'https://packages.debian.org/trixie', ecosystem: 'debian', metadata: { 'codename' => 'trixie' })
    @ecosystem = @registry.ecosystem_instance
    @package = @registry.packages.create!(name: 'ruby-rack', ecosystem: 'debian', latest_release_number: '3.1.20-0+deb13u2',
                                          homepage: 'https://rack.github.io/', repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack',
                                          metadata: { 'component' => 'main' })
    @sources = 'https://sources.debian.org/data/main/r/ruby-rack/3.1.20-0%2Bdeb13u2'
    @salsa = 'https://salsa.debian.org/ruby-team/ruby-rack/-/raw/HEAD'
  end

  test 'Debian upstream metadata recognises shared GitLab hosts' do
    url = 'https://gitlab.cern.ch/VecGeom/VecGeom'
    assert_equal url, @ecosystem.homepage_upstream_repository(url)[:upstream_repository_url]
  end

  test 'a Salsa 429 defers other packages without blocking Debian Sources' do
    stub_request(:get, %r{https://sources\.debian\.org/}).to_return(status: 404)
    salsa = stub_request(:get, "#{@salsa}/debian/upstream/metadata")
      .to_return(status: 429, headers: { 'Retry-After' => '1800' }).then.to_return(body: UPSTREAM_METADATA)
    worker = UpdateUpstreamRepositoryWorker.new
    error = assert_raises(Ecosystem::Deb::SalsaRateLimited) { worker.perform(@package.id) }
    assert_in_delta 1800, REDIS.ttl(Ecosystem::Deb::SALSA_COOLDOWN), 2
    assert_operator worker.sidekiq_retry_in_block.call(0, error, {}), :>=, 1798

    other = @registry.packages.create!(name: 'other', ecosystem: 'debian', latest_release_number: '1.0',
                                       repository_url: 'https://salsa.debian.org/team/other')
    assert_raises(Ecosystem::Deb::SalsaRateLimited) { UpdateUpstreamRepositoryWorker.new.perform(other.id) }
    assert_nil other.reload.metadata.to_h['upstream_repository_checked']
    stub_request(:get, %r{https://sources\.debian\.org/data/main/o/other/}).to_return(body: UPSTREAM_METADATA)
    worker.perform(other.id)
    assert_equal '1.0', other.reload.metadata['upstream_repository_checked']

    REDIS.del(Ecosystem::Deb::SALSA_COOLDOWN)
    worker.perform(@package.id)
    assert_requested salsa, times: 2
    assert_equal @package.latest_release_number, @package.reload.metadata['upstream_repository_checked']
  ensure
    REDIS.del(Ecosystem::Deb::SALSA_COOLDOWN)
  end

  test 'Salsa accepts an HTTP date and backs off without a valid Retry-After' do
    stub_request(:get, %r{https://sources\.debian\.org/}).to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata")
      .to_return(status: 429, headers: { 'Retry-After' => 1.hour.from_now.httpdate }).then.to_return(status: 429)
    [3600, 900].each do |seconds|
      assert_raises(Ecosystem::Deb::SalsaRateLimited) { UpdateUpstreamRepositoryWorker.new.perform(@package.id) }
      assert_in_delta seconds, REDIS.ttl(Ecosystem::Deb::SALSA_COOLDOWN), 2
      REDIS.del(Ecosystem::Deb::SALSA_COOLDOWN)
    end
  ensure
    REDIS.del(Ecosystem::Deb::SALSA_COOLDOWN)
  end

  test 'map_package_metadata adds a homepage that is a repository' do
    result = @ecosystem.map_package_metadata(name: 'ruby-rack', homepage: 'https://github.com/rack/rack', repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack',
                                             metadata: { component: 'main' })

    assert_equal 'https://github.com/rack/rack', result[:metadata][:upstream_repository_url]
    assert_equal 'homepage', result[:metadata][:upstream_repository_source]
  end

  test 'map_package_metadata adds no upstream repository for a homepage that is not a repository' do
    result = @ecosystem.map_package_metadata(name: 'ruby-rack', homepage: 'https://rack.github.io/', repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack',
                                             metadata: { component: 'main' })

    assert_equal 'https://salsa.debian.org/ruby-team/ruby-rack', result[:repository_url]
    assert_not result[:metadata].key?(:upstream_repository_url)
  end

  test 'update_upstream_repository reads Repository-Browse from debian/upstream/metadata on sources.debian.org' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 200, body: UPSTREAM_METADATA)

    @ecosystem.update_upstream_repository(@package)

    metadata = @package.reload.metadata
    assert_equal 'https://github.com/rack/rack', metadata['upstream_repository_url']
    assert_equal 'debian/upstream/metadata', metadata['upstream_repository_source']
    assert_equal '3.1.20-0+deb13u2', metadata['upstream_repository_checked']
    assert_equal 'main', metadata['component']
    assert_equal 'https://salsa.debian.org/ruby-team/ruby-rack', @package.repository_url
  end

  test 'update_upstream_repository falls back to salsa then to the debian/copyright Source header' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{@sources}/debian/copyright").to_return(status: 200, body: COPYRIGHT)

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
    assert_equal 'debian/copyright', @package.metadata['upstream_repository_source']
  end

  test 'update_upstream_repository reads Repository when debian/upstream/metadata is not valid YAML' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 200, body: "Repository: https://gitlab.com/rack/rack.git\nName: [broken\n")

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://gitlab.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'update_upstream_repository reads a continued Source field and skips urls that are not repositories' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{@sources}/debian/copyright").to_return(status: 200, body: <<~TEXT)
      Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
      Source: https://rack.github.io/
       https://github.com/rack/rack/releases
    TEXT

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'update_upstream_repository marks the version checked when no packaging file names a repository' do
    stub_request(:get, /sources\.debian\.org|salsa\.debian\.org/).to_return(status: 404)

    @ecosystem.update_upstream_repository(@package)

    assert_nil @package.reload.metadata['upstream_repository_url']
    assert_equal '3.1.20-0+deb13u2', @package.metadata['upstream_repository_checked']
  end

  test 'falling back to the homepage replaces the packaging upstream ID' do
    @package.update!(homepage: 'https://github.com/rack/rack-homepage',
                     metadata: { 'component' => 'main', 'upstream_repository_url' => 'https://github.com/old/rack',
                                 'upstream_repository_source' => 'debian/copyright', 'upstream_repository_id' => 123 })
    stub_request(:get, /sources\.debian\.org|salsa\.debian\.org/).to_return(status: 404)
    stub_request(:get, LOOKUP).with(query: { url: @package.homepage }).to_return(body: '{"id":456}')

    assert_difference -> { ResolveUpstreamRepositoryWorker.jobs.size }, 1 do
      UpdateUpstreamRepositoryWorker.new.perform(@package.id)
    end

    assert_equal 'https://github.com/rack/rack-homepage', @package.reload.metadata['upstream_repository_url']
    assert_equal 'homepage', @package.metadata['upstream_repository_source']
    assert_nil @package.metadata['upstream_repository_id']
    assert_nil @package.clickhouse_upstream_repository_id
    ResolveUpstreamRepositoryWorker.new.perform(@package.id)
    assert_equal 456, @package.reload.metadata['upstream_repository_id']
    assert_equal 456, @package.clickhouse_upstream_repository_id
  end

  test 'a packaging response for an older version leaves the newer upstream untouched' do
    metadata = { 'component' => 'main', 'upstream_repository_checked' => '3.1.20-0+deb13u3',
                 'upstream_repository_url' => 'https://github.com/new/rack', 'upstream_repository_id' => 789,
                 'upstream_repository_source' => 'debian/copyright' }
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return do
      @package.update!(latest_release_number: '3.1.20-0+deb13u3', metadata: metadata)
      { body: UPSTREAM_METADATA }
    end

    assert_no_difference -> { ResolveUpstreamRepositoryWorker.jobs.size } do
      UpdateUpstreamRepositoryWorker.new.perform(@package.id)
    end
    assert_equal metadata, @package.reload.metadata
  end

  test 'update_upstream_repository raises on a server error without marking the version checked' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 503)

    assert_raises(Ecosystem::Deb::PackagingFileError) { @ecosystem.update_upstream_repository(@package) }
    assert_nil @package.reload.metadata['upstream_repository_checked']
  end

  test 'the worker uses Salsa when Debian Sources denies access' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 403)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(body: UPSTREAM_METADATA)

    UpdateUpstreamRepositoryWorker.new.perform(@package.id)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
    assert_equal @package.latest_release_number, @package.metadata['upstream_repository_checked']
  end

  test 'a forbidden source and missing fallback preserve the upstream and retry later' do
    @package.update!(metadata: { 'upstream_repository_url' => 'https://github.com/rack/rack',
                                 'upstream_repository_source' => 'debian/upstream/metadata' })
    stub_request(:get, %r{https://sources\.debian\.org/}).to_return(status: 403)
    stub_request(:get, %r{https://salsa\.debian\.org/}).to_return(status: 404)
    worker = UpdateUpstreamRepositoryWorker.new
    error = assert_raises(Ecosystem::Deb::SourcesForbidden) { worker.perform(@package.id) }
    assert_operator worker.sidekiq_retry_in_block.call(0, error, {}), :>=, 3600
    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
    assert_nil @package.metadata['upstream_repository_checked']
  end

  test 'copyright cannot replace a stored upstream when access to metadata is denied' do
    @package.update!(metadata: { 'upstream_repository_url' => 'https://github.com/example/original',
                                 'upstream_repository_source' => 'debian/upstream/metadata' })
    stub_request(:get, %r{https://sources\.debian\.org/}).to_return(status: 403)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/copyright").to_return(body: COPYRIGHT)

    worker = UpdateUpstreamRepositoryWorker.new
    assert_raises(Ecosystem::Deb::SourcesForbidden) { worker.perform(@package.id) }
    assert_equal 'https://github.com/example/original', @package.reload.metadata['upstream_repository_url']
    assert_nil @package.metadata['upstream_repository_checked']

    @package.update!(metadata: {})
    worker.perform(@package.id)
    assert_equal 'debian/copyright', @package.reload.metadata['upstream_repository_source']
  end

  test 'Salsa denials still use the normal retry policy' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 403)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 403)
    worker = UpdateUpstreamRepositoryWorker.new
    error = assert_raises(Ecosystem::Deb::PackagingFileForbidden) { worker.perform(@package.id) }
    assert_instance_of Ecosystem::Deb::PackagingFileForbidden, error
    assert_nil worker.sidekiq_retry_in_block.call(0, error, {})
    assert_nil @package.reload.metadata['upstream_repository_checked']
  end

  test 'update_upstream_repository raises a separate error for a 403 without marking the version checked' do
    @package.update!(repository_url: nil)
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 403)

    error = assert_raises(Ecosystem::Deb::PackagingFileError) { @ecosystem.update_upstream_repository(@package) }

    assert_instance_of Ecosystem::Deb::SourcesForbidden, error
    assert_nil @package.reload.metadata['upstream_repository_checked']
  end

  test 'update_upstream_repository encodes an epoch in the sources.debian.org path' do
    @package.update!(latest_release_number: '2:9.1.1230-2')
    stub_request(:get, 'https://sources.debian.org/data/main/r/ruby-rack/2%3A9.1.1230-2/debian/upstream/metadata').to_return(status: 200, body: UPSTREAM_METADATA)

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'ubuntu reads the packaging files from salsa only' do
    registry = Registry.create!(name: 'ubuntu-24.04', version: '24.04', url: 'https://launchpad.net/ubuntu/noble', ecosystem: 'ubuntu', metadata: { 'codename' => 'noble' })
    package = registry.packages.create!(name: 'ruby-rack', ecosystem: 'ubuntu', latest_release_number: '3.0.8-2',
                                        repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack', metadata: { 'component' => 'universe' })
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 200, body: UPSTREAM_METADATA)

    registry.ecosystem_instance.update_upstream_repository(package)

    assert_equal 'https://github.com/rack/rack', package.reload.metadata['upstream_repository_url']
    assert_not_requested :get, /sources\.debian\.org/
  end

  test 'parse_source_entry drops clone arguments and unexpanded templates from Vcs-Browser' do
    entry = "Package: ruby-rack\nVersion: 3.0.8-2\nVcs-Browser: %s\n"

    with_arguments = @ecosystem.parse_source_entry(format(entry, 'https://salsa.debian.org/ruby-team/ruby-rack -b debian/sid'), 'main')
    template = @ecosystem.parse_source_entry(format(entry, 'https://salsa.debian.org/debian/{{source}}'), 'main')
    bad_component = @ecosystem.parse_source_entry(format(entry, 'mailto:/foo'), 'main')

    assert_equal 'https://salsa.debian.org/ruby-team/ruby-rack', with_arguments[:repository_url]
    assert_nil template[:repository_url]
    assert_nil bad_component[:repository_url]
  end

  test 'update_upstream_repository reads salsa when the stored repository url has clone arguments' do
    @package.update!(repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack -b debian/sid')
    stub_request(:get, %r{sources\.debian\.org}).to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 200, body: UPSTREAM_METADATA)

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'update_upstream_repository reads salsa when only the page path after the project is a template' do
    @package.update!(repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack/-/tree/{{branch}}')
    stub_request(:get, %r{sources\.debian\.org}).to_return(status: 404)
    stub_request(:get, "#{@salsa}/debian/upstream/metadata").to_return(status: 200, body: UPSTREAM_METADATA)

    @ecosystem.update_upstream_repository(@package)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'update_upstream_repository marks the version checked when the stored repository url is an unexpanded template' do
    @package.update!(repository_url: 'https://salsa.debian.org/debian/{{source}}')
    stub_request(:get, %r{sources\.debian\.org}).to_return(status: 404)

    @ecosystem.update_upstream_repository(@package)

    assert_equal '3.1.20-0+deb13u2', @package.reload.metadata['upstream_repository_checked']
    assert_not_requested :get, /salsa\.debian\.org/
  end

  test 'merge_existing_metadata keeps a packaging value and the checked version over the homepage' do
    existing = { 'component' => 'main', 'upstream_repository_url' => 'https://github.com/rack/rack',
                 'upstream_repository_source' => 'debian/upstream/metadata', 'upstream_repository_checked' => '1.0-1' }
    merged = @ecosystem.merge_existing_metadata(existing, { component: 'main', upstream_repository_url: 'https://github.com/other/rack', upstream_repository_source: 'homepage' })

    assert_equal 'https://github.com/rack/rack', merged['upstream_repository_url']
    assert_equal 'debian/upstream/metadata', merged['upstream_repository_source']
    assert_equal '1.0-1', merged['upstream_repository_checked']
  end

  test 'merge_existing_metadata replaces a homepage value with the new homepage' do
    existing = { 'upstream_repository_url' => 'https://github.com/old/rack', 'upstream_repository_source' => 'homepage' }

    assert_not @ecosystem.merge_existing_metadata(existing, { component: 'main' }).key?('upstream_repository_url')
  end

  test 'after_package_synced enqueues the worker until the latest version is checked' do
    assert_difference -> { UpdateUpstreamRepositoryWorker.jobs.size }, 1 do
      @ecosystem.after_package_synced(@package)
    end

    @package.update!(metadata: @package.metadata.merge('upstream_repository_checked' => @package.latest_release_number))
    assert_no_difference -> { UpdateUpstreamRepositoryWorker.jobs.size } do
      @ecosystem.after_package_synced(@package)
    end
  end

  test 'a sync keeps the upstream repository found in the packaging files' do
    @package.update!(metadata: { 'component' => 'main', 'upstream_repository_url' => 'https://github.com/rack/rack', 'upstream_repository_id' => 456,
                                 'upstream_repository_source' => 'debian/upstream/metadata', 'upstream_repository_checked' => '3.1.20-0+deb13u2' })
    @ecosystem.stubs(:fetch_package_metadata).returns({ name: 'ruby-rack', version: '3.1.20-0+deb13u2', homepage: 'https://rack.github.io/',
                                                         repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack', metadata: { component: 'main', priority: 'optional' } })
    @registry.stubs(:ecosystem_instance).returns(@ecosystem)
    Package.any_instance.stubs(:update_repo_metadata_async)

    assert_no_difference -> { UpdateUpstreamRepositoryWorker.jobs.size } do
      @registry.sync_package('ruby-rack')
    end

    metadata = @package.reload.metadata
    assert_equal 'https://github.com/rack/rack', metadata['upstream_repository_url']
    assert_equal 'debian/upstream/metadata', metadata['upstream_repository_source']
    assert_equal 'optional', metadata['priority']
    assert_equal 456, metadata['upstream_repository_id']
  end

  test 'syncing a new version of an existing package keeps its build dependencies' do
    @package.update!(metadata: { 'component' => 'main', 'upstream_repository_url' => 'https://github.com/rack/rack',
                                 'upstream_repository_source' => 'debian/upstream/metadata', 'upstream_repository_checked' => '3.1.20-0+deb13u1' })
    @package.versions.create!(number: '3.1.20-0+deb13u1')
    @ecosystem.stubs(:fetch_package_metadata).returns({ name: 'ruby-rack', version: '3.1.20-0+deb13u2', homepage: 'https://rack.github.io/',
                                                         repository_url: 'https://salsa.debian.org/ruby-team/ruby-rack',
                                                         metadata: { component: 'main', build_depends: 'debhelper-compat (= 13), gem2deb (>= 1)' } })
    @registry.stubs(:ecosystem_instance).returns(@ecosystem)
    Package.any_instance.stubs(:update_repo_metadata_async)

    @registry.sync_package('ruby-rack')

    version = @package.versions.find_by!(number: '3.1.20-0+deb13u2')
    assert_equal %w[debhelper-compat gem2deb], version.dependencies.order(:package_name).pluck(:package_name)
    assert_equal 'debian/upstream/metadata', @package.reload.metadata['upstream_repository_source']
  end

  test 'the worker reads copyright from the package directory in a legacy Salsa tree URL' do
    project = 'https://salsa.debian.org/rust-team/debcargo-conf'
    @package.update!(name: 'rust-lcms2', repository_url: "#{project}/tree/master/src/lcms2/", homepage: nil)
    stub_request(:get, %r{https://sources\.debian\.org/}).to_return(status: 404)
    raw = "#{project}/-/raw/master/src/lcms2/debian"
    stub_request(:get, "#{raw}/upstream/metadata").to_return(status: 404)
    stub_request(:get, "#{raw}/copyright").to_return(body: "Source: https://github.com/kornelski/rust-lcms2.git\n")

    UpdateUpstreamRepositoryWorker.new.perform(@package.id)

    assert_equal 'https://github.com/kornelski/rust-lcms2', @package.reload.metadata['upstream_repository_url']
    assert_equal 'debian/copyright', @package.metadata['upstream_repository_source']
    assert_equal @package.latest_release_number, @package.metadata['upstream_repository_checked']
  end

  test 'Ubuntu preserves legacy Salsa refs and directories without browser annotations' do
    ubuntu = Ecosystem::Ubuntu.new(@registry)
    project = 'https://salsa.debian.org/rust-team/debcargo-conf'
    {
      '/tree/debian/sid' => 'debian/sid',
      '.git/tree/master/src/lcms2' => 'master/src/lcms2',
      '/tree/master/src/lcms2?ref_type=heads' => 'master/src/lcms2',
      '/tree/master/src/lcms2#readme' => 'master/src/lcms2'
    }.each do |suffix, tree|
      package = Package.new(name: 'rust-lcms2', repository_url: project + suffix)
      assert_equal ["#{project}/-/raw/#{tree}/debian/copyright"],
                   ubuntu.packaging_file_urls(package, '1.0-1', 'debian/copyright'), suffix
    end
  end

  test 'packaging files are read from salsa projects in nested groups' do
    { 'https://salsa.debian.org/python-team/packages/python-rack' => 'https://salsa.debian.org/python-team/packages/python-rack',
      'https://salsa.debian.org/debian/tree/master' => 'https://salsa.debian.org/debian/tree/master',
      'https://salsa.debian.org/ruby-team/ruby-rack/-/tree/debian/main' => 'https://salsa.debian.org/ruby-team/ruby-rack',
      'https://salsa.debian.org/ruby-team/ruby-rack.git' => 'https://salsa.debian.org/ruby-team/ruby-rack' }.each do |vcs, project|
      package = Package.new(name: 'rack', repository_url: vcs)
      assert_equal ["#{project}/-/raw/HEAD/debian/copyright"], Ecosystem::Ubuntu.new(@registry).packaging_file_urls(package, '1.0-1', 'debian/copyright'), vcs
    end

    assert_equal [], Ecosystem::Ubuntu.new(@registry).packaging_file_urls(Package.new(name: 'rack', repository_url: 'https://salsa.debian.org/ruby-rack'), '1.0-1', 'debian/copyright')
    assert_equal [], Ecosystem::Ubuntu.new(@registry).packaging_file_urls(Package.new(name: 'rack', repository_url: 'https://git.launchpad.net/ubuntu/+source/rack'), '1.0-1', 'debian/copyright')
  end

  test 'Debian GitLab defaults apply only to upstream links and skip site pages' do
    original = ENV.delete('GITLAB_HOSTS')
    with_forges = ENV.delete('FORGE_HOSTS')
    url = 'https://invent.kde.org/teams/vdg/issues'
    assert_nil UrlParser.try_all(url)
    assert_equal url, @ecosystem.homepage_upstream_repository(url)[:upstream_repository_url]
    assert_empty @ecosystem.homepage_upstream_repository('https://invent.kde.org/explore/projects')
    body = "Source: https://gitlab.freedesktop.org/groups/xorg/-/issues https://gitlab.freedesktop.org/xorg/app/xdm/tree/main"
    assert_equal 'https://gitlab.freedesktop.org/xorg/app/xdm', @ecosystem.copyright_source_repository(body)
  ensure
    ENV['GITLAB_HOSTS'] = original
    ENV['FORGE_HOSTS'] = with_forges
  end

  test 'rechecking a homepage fallback recovers a nested GNOME repository and leaves Salsa intact' do
    @package.update!(metadata: { 'upstream_repository_checked' => @package.latest_release_number,
                                 'upstream_repository_url' => 'https://github.com/org/mirror', 'upstream_repository_source' => 'homepage' })
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(body: "Repository: https://gitlab.gnome.org/World/Phosh/gmobile.git")

    UpdateUpstreamRepositoryWorker.new.perform(@package.id)

    assert_equal 'https://gitlab.gnome.org/World/Phosh/gmobile', @package.reload.metadata['upstream_repository_url']
    assert_equal 'https://salsa.debian.org/ruby-team/ruby-rack', @package.repository_url
  end

  test 'a recheck uses the stored KDE homepage when the packaging files are missing' do
    @package.update!(homepage: 'https://invent.kde.org/utilities/kate/-/issues')
    stub_request(:get, %r{sources\.debian\.org|salsa\.debian\.org}).to_return(status: 404)

    UpdateUpstreamRepositoryWorker.new.perform(@package.id)

    assert_equal 'https://invent.kde.org/utilities/kate', @package.reload.metadata['upstream_repository_url']
    assert_equal 'homepage', @package.metadata['upstream_repository_source']
  end

  test 'Ubuntu resolves a legacy freedesktop wiki homepage to its project' do
    registry = Registry.create!(name: 'ubuntu-24.04', version: '24.04', url: 'https://launchpad.net/ubuntu/noble', ecosystem: 'ubuntu')
    package = registry.packages.create!(name: 'geoclue-2.0', ecosystem: 'ubuntu', latest_release_number: '2.7.0-1',
                                        homepage: 'https://gitlab.freedesktop.org/geoclue/geoclue/wikis/home')

    UpdateUpstreamRepositoryWorker.new.perform(package.id)

    assert_equal 'https://gitlab.freedesktop.org/geoclue/geoclue', package.reload.metadata['upstream_repository_url']
  end

  test 'packaging files resolve a separate upstream ID without replacing Salsa' do
    @package.update!(repo_metadata: { 'id' => 123 }, metadata: { 'component' => 'main',
      'upstream_repository_url' => 'https://github.com/old/rack', 'upstream_repository_id' => 456 })
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(body: UPSTREAM_METADATA)
    stub_request(:get, LOOKUP).with(query: { url: 'https://github.com/rack/rack' }).to_return(body: '{"id":789}')

    assert_difference -> { ResolveUpstreamRepositoryWorker.jobs.size }, 1 do
      UpdateUpstreamRepositoryWorker.new.perform(@package.id)
    end
    assert_nil @package.reload.metadata['upstream_repository_id']
    ResolveUpstreamRepositoryWorker.new.perform(@package.id)
    assert_equal 789, @package.reload.metadata['upstream_repository_id']
    assert_equal 789, @package.clickhouse_upstream_repository_id
    assert_equal 123, @package.repository_id
    assert_equal 'main', @package.metadata['component']

    stub_request(:get, /sources\.debian\.org|salsa\.debian\.org/).to_return(status: 404)
    UpdateUpstreamRepositoryWorker.new.perform(@package.id)
    assert_nil @package.reload.metadata['upstream_repository_url']
    assert_nil @package.metadata['upstream_repository_id']
    assert_nil @package.clickhouse_upstream_repository_id
  end

  test 'a checked Ubuntu release resolves a changed homepage and keeps its ID across syncs' do
    registry = Registry.create!(name: 'ubuntu-24.04', version: '24.04', url: 'https://launchpad.net/ubuntu/noble', ecosystem: 'ubuntu')
    package = registry.packages.create!(name: 'ruby-rack', ecosystem: 'ubuntu', latest_release_number: '1.0-1',
      metadata: { upstream_repository_checked: '1.0-1', upstream_repository_source: 'homepage',
                  upstream_repository_url: 'https://github.com/old/rack', upstream_repository_id: 123 })
    data = { name: package.name, version: '1.0-1', homepage: 'https://github.com/rack/rack', metadata: { component: 'main' } }
    assert_equal 123, package.reload.clickhouse_upstream_repository_id
    registry.ecosystem_instance.stubs(:fetch_package_metadata).returns(data)
    stub_request(:get, LOOKUP).with(query: { url: data[:homepage] }).to_return(body: '{"id":456}')

    assert_difference -> { ResolveUpstreamRepositoryWorker.jobs.size }, 1 do
      registry.sync_package(package.name, force: true)
    end
    assert_nil package.reload.metadata['upstream_repository_id']
    assert_nil package.clickhouse_upstream_repository_id
    ResolveUpstreamRepositoryWorker.new.perform(package.id)
    assert_no_difference -> { ResolveUpstreamRepositoryWorker.jobs.size } do
      registry.sync_package(package.name, force: true)
    end
    assert_equal 456, package.reload.metadata['upstream_repository_id']
    assert_equal 456, package.clickhouse_upstream_repository_id
    data[:homepage] = nil
    registry.sync_package(package.name, force: true)
    assert_nil package.reload.metadata['upstream_repository_id']
    assert_nil package.clickhouse_upstream_repository_id
  end

  test 'a late lookup cannot attach the previous ID after a package sync changes the homepage' do
    url = 'https://github.com/old/rack'
    @package.update!(metadata: { upstream_repository_url: url, upstream_repository_source: 'homepage' })
    @ecosystem.stubs(:fetch_package_metadata).returns({ name: @package.name, version: @package.latest_release_number,
      homepage: 'https://github.com/rack/rack', repository_url: @package.repository_url, metadata: { component: 'main' } })
    stub_request(:get, LOOKUP).with(query: { url: url }).to_return do
      @registry.sync_package(@package.name, force: true)
      { body: '{"id":456}' }
    end
    ResolveUpstreamRepositoryWorker.new.perform(@package.id)
    assert_nil @package.reload.metadata['upstream_repository_id']
    assert_equal 'https://github.com/rack/rack', @package.metadata['upstream_repository_url']
  end

  test 'a missing upstream stays unresolved and temporary Repos errors reach Sidekiq' do
    url = 'https://github.com/rack/rack'
    @package.update!(metadata: { upstream_repository_url: url })
    stub_request(:get, LOOKUP).with(query: { url: url }).to_return({ status: 404 }, { status: 503 })
    worker = ResolveUpstreamRepositoryWorker.new
    worker.perform(@package.id)
    assert_nil @package.reload.metadata['upstream_repository_id']
    assert_raises(EcosystemsApiClient::ServerError) { worker.perform(@package.id) }
  end

  test 'the worker updates the package' do
    stub_request(:get, "#{@sources}/debian/upstream/metadata").to_return(status: 200, body: UPSTREAM_METADATA)

    UpdateUpstreamRepositoryWorker.new.perform(@package.id)

    assert_equal 'https://github.com/rack/rack', @package.reload.metadata['upstream_repository_url']
  end

  test 'the worker ignores packages from ecosystems without upstream repositories' do
    registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    package = registry.packages.create!(name: 'rand', ecosystem: 'cargo')

    assert_nothing_raised { UpdateUpstreamRepositoryWorker.new.perform(package.id) }
    assert_nothing_raised { UpdateUpstreamRepositoryWorker.new.perform(0) }
  end
end
