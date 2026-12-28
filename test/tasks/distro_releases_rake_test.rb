require 'test_helper'
require 'rake'

class DistroReleasesRakeTest < ActiveSupport::TestCase
  def check_releases
    task = Rake::Task['distro:check_releases']
    task.reenable
    task.invoke
    0
  rescue SystemExit => e
    e.status
  end

  def stub_feed(product, releases)
    rows = releases.map { |name| { name: name, releaseDate: '2026-01-01' } }
    stub_request(:get, "https://endoflife.date/api/v1/products/#{product}/")
      .to_return(body: { result: { releases: rows } }.to_json)
  end

  def sync_lifecycles
    task = Rake::Task['distro:sync_lifecycles']
    task.reenable
    task.invoke
  end

  def registry(ecosystem, version)
    name = "#{ecosystem}-#{version}"
    Registry.create!(name: name, ecosystem: ecosystem, version: version, url: "https://example.org/#{name}")
  end

  test 'sync reports publishing restrictions only for the named registries' do
    deno = Registry.create!(name: 'Deno.land', ecosystem: 'deno', url: 'https://deno.land',
                            metadata: { 'funded_packages_count' => 7 })
    mirror = Registry.create!(name: 'mirror.example.org', ecosystem: 'deno', url: 'https://mirror.example.org')
    bower = Registry.create!(name: 'bower.io', ecosystem: 'bower', url: 'https://bower.io')
    pods = Registry.create!(name: 'cocoapods.org', ecosystem: 'cocoapods', url: 'https://cocoapods.org')
    assert_silent { sync_lifecycles }

    assert_equal 7, deno.reload.metadata['funded_packages_count']
    snapshot = deno.metadata.fetch('lifecycle')
    assert_equal 'read_only', snapshot['status']
    assert_equal 'JSR', snapshot['replacement']
    assert_nil snapshot.fetch('support_end')
    refute mirror.reload.metadata.key?('lifecycle')
    assert_equal 'read_only', bower.reload.metadata.dig('lifecycle', 'status')
    assert_equal 'npm', bower.metadata.dig('lifecycle', 'replacement')
    assert_equal 'read_only', pods.reload.metadata.dig('lifecycle', 'status')
    assert_equal 'Swift Package Manager', pods.metadata.dig('lifecycle', 'replacement')

    travel 1.week do
      assert_silent { sync_lifecycles }
      assert_equal snapshot, deno.reload.metadata['lifecycle']
    end
  end

  def with_registry_config
    Dir.mktmpdir do |dir|
      config = Pathname.new(dir).join('config')
      config.mkpath
      FileUtils.cp(Rails.root.join('config/distro_releases.yml'), config)
      Rails.stubs(:root).returns(Pathname.new(dir))
      yield config.join('read_only_registries.yml')
    end
  end

  test 'removing a read-only entry withdraws only that advisory' do
    bower = Registry.create!(name: 'Bower.io', ecosystem: 'bower', url: 'https://bower.io',
                             metadata: { 'funded_packages_count' => 7 })
    deno = Registry.create!(name: 'deno.land', ecosystem: 'deno', url: 'https://deno.land')
    sync_lifecycles
    assert_equal 'read_only', bower.reload.metadata.dig('lifecycle', 'status')
    entries = YAML.safe_load_file(Rails.root.join('config/read_only_registries.yml'))
    with_registry_config do |path|
      path.write(entries.except('bower.io').to_yaml)
      sync_lifecycles
      assert_equal({ 'funded_packages_count' => 7 }, bower.reload.metadata)
      assert_equal 'read_only', deno.reload.metadata.dig('lifecycle', 'status')

      path.write('{}')
      sync_lifecycles
      refute deno.reload.metadata.key?('lifecycle')
    end
  end

  test 'invalid read-only configuration preserves advisories while distribution feeds still refresh' do
    bower = Registry.create!(name: 'bower.io', ecosystem: 'bower', url: 'https://bower.io')
    sync_lifecycles
    previous = bower.reload.metadata.fetch('lifecycle')
    debian = registry('debian', '13')
    entry = { 'source' => 'https://deno.land/x', 'checked_at' => '2025-01-01T00:00:00Z' }
    invalid = [nil, '', '[', '[]', 'deno.land: {}',
               { 'deno.land' => entry.merge('replacment' => 'JSR') }.to_yaml,
               { 'deno.land' => entry.merge('replacement' => ' ') }.to_yaml,
               { 'deno.land' => entry, 'Deno.land' => entry }.to_yaml,
               "deno.land: {}\ndeno.land: {source: example, checked_at: '2025-01-01T00:00:00Z'}"]
    %w[invalid 2025-02-30T00:00:00Z 2025-01-01T00:00:00 2099-01-01T00:00:00Z].each do |timestamp|
      invalid << { 'deno.land' => entry.merge('checked_at' => timestamp) }.to_yaml
    end
    with_registry_config do |path|
      invalid.each do |content|
        path.write(content) unless content.nil?
        debian.update!(metadata: {})
        _, error = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
        assert_includes error, 'read_only_registries'
        assert_equal previous, bower.reload.metadata['lifecycle']
        assert_equal '2026-01-01', debian.reload.metadata.dig('lifecycle', 'release_date')
      end
    end
  end

  test 'manual advisories cannot replace distribution dates when the feed is unavailable' do
    debian = registry('Debian', '13')
    sync_lifecycles
    previous = debian.reload.metadata.fetch('lifecycle')
    stub_feed('debian', [])
    with_registry_config do |path|
      path.write({ debian.name => { 'source' => 'example', 'checked_at' => '2025-01-01T00:00:00Z' } }.to_yaml)
      _, error = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
      assert_includes error, 'read_only_registries'
      assert_includes error, debian.name
      assert_equal previous, debian.reload.metadata['lifecycle']
    end
  end

  test 'a failed registry update and a feed with the same name report separate errors' do
    invalid = Registry.create!(name: 'debian', ecosystem: 'bower', url: 'https://example.org/debian')
    invalid.update_column(:metadata, { 'rate_limit' => -1 })
    deno = Registry.create!(name: 'deno.land', ecosystem: 'deno', url: 'https://deno.land')
    registry('debian', '13')
    stub_feed('debian', [])
    entry = { 'source' => 'example', 'checked_at' => '2025-01-01T00:00:00Z' }
    with_registry_config do |path|
      path.write({ invalid.name => entry, deno.name => entry.dup }.to_yaml)
      _, error = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
      assert_includes error, 'read_only_registries/debian'
      assert_includes error, 'no published releases'
      assert_equal 'read_only', deno.reload.metadata.dig('lifecycle', 'status')
    end
  end

  test 'an overlapping lifecycle task skips the feed and leaves the lock with the first run' do
    debian = registry('debian', '13')
    with_rake_lock('distro:sync_lifecycles') do |owned|
      assert_output(/Skipping distro:sync_lifecycles/) { sync_lifecycles }
      assert owned.call
      assert_not_requested :get, DistroReleaseChecker.feed_url('debian')
    end
    sync_lifecycles
    assert_equal '2026-01-01', debian.reload.metadata.dig('lifecycle', 'release_date')
  end

  test 'reseeding a registry read before a lifecycle sync preserves the committed dates' do
    stale = registry('openbsd', '8.0')
    sync_lifecycles
    previous = Registry.find(stale.id).metadata.fetch('lifecycle')
    Registry.stubs(:find_or_initialize_by).with(url: stale.url).returns(stale)
    Registry.seed(url: stale.url, metadata: { sqlports_version: '7.55' })
    assert_equal '7.55', stale.reload.metadata['sqlports_version']
    assert_equal previous, stale.metadata['lifecycle']
  end

  test 'RPM registries use their own feeds and share only the RHEL maintenance end' do
    load Rails.root.join('db/rpm_seeds.rb')
    products = { 'amazon-linux' => '2023', 'mageia' => '10', 'fedora' => '45', 'centos-stream' => '10', 'almalinux' => '10', 'rocky-linux' => '10', 'rhel' => '10' }
    products.each do |product, version|
      rows = [version, (version.to_i - 1).to_s].map do |name|
        { name: name, releaseDate: '2025-05-01', eolFrom: name == '9' ? '2032-05-31' : '2035-05-31', eoesFrom: '2039-05-31' }
      end
      stub_request(:get, DistroReleaseChecker.feed_url(product)).to_return(body: { result: { releases: rows } }.to_json)
    end
    assert_silent { sync_lifecycles }

    rolling = Registry.find_by!(name: 'openmandriva-rolling').metadata.fetch('lifecycle')
    assert_equal true, rolling['rolling']
    assert_equal 'config/rpm.yml', rolling['source']
    euler = Registry.find_by!(name: 'openeuler-24.03-LTS-SP2').metadata.fetch('lifecycle')
    assert_operator Date.iso8601(euler.fetch('support_end')), :<, Date.current
    assert_equal true, Registry.find_by!(name: 'opensuse-tumbleweed').metadata.dig('lifecycle', 'rolling')
    { 'amazonlinux-2023' => 'amazon-linux', 'mageia-10' => 'mageia', 'fedora-45' => 'fedora', 'centos-stream-10' => 'centos-stream', 'almalinux-10' => 'almalinux',
      'rocky-10' => 'rocky-linux' }.each do |name, product|
      lifecycle = Registry.find_by!(name: name).metadata.fetch('lifecycle')
      assert_equal DistroReleaseChecker.feed_url(product), lifecycle['source']
      assert_equal '2025-05-01', lifecycle['release_date']
    end
    { 'ubi-9' => '2032-05-31', 'epel-10' => '2035-05-31' }.each do |name, expected|
      lifecycle = Registry.find_by!(name: name).metadata.fetch('lifecycle')
      assert_equal DistroReleaseChecker.feed_url('rhel'), lifecycle['source']
      assert_equal expected, lifecycle['support_end']
      assert_nil lifecycle.fetch('release_date')
      assert_nil lifecycle.fetch('extended_support_end')
    end
    assert_requested :get, DistroReleaseChecker.feed_url('rhel'), times: 1
  end

  test 'DEB derivatives use their own release data without inheriting Debian support dates' do
    load Rails.root.join('db/deb_seeds.rb')
    stub_request(:get, DistroReleaseChecker.feed_url('devuan')).to_return(
      body: { result: { releases: [{ name: '6', releaseDate: '2025-11-02', eolFrom: '2030-06-30' }] } }.to_json
    )
    assert_silent { sync_lifecycles }
    kali = Registry.find_by!(name: 'kali-rolling').metadata
    assert_equal 'kali', kali['distro']
    assert_equal true, kali.dig('lifecycle', 'rolling')
    assert_equal 'config/deb.yml', kali.dig('lifecycle', 'source')
    assert_equal '2030-06-30', Registry.find_by!(name: 'devuan-6').metadata.dig('lifecycle', 'support_end')
    %w[pureos-11 parrot-7 raspbian-trixie].each do |name|
      snapshot = Registry.find_by!(name: name).metadata.fetch('lifecycle')
      assert_equal false, snapshot.fetch('rolling')
      assert_nil snapshot.fetch('support_end')
      refute snapshot.key?('missing_since')
    end
    parrot = Registry.find_by!(name: 'parrot-7')
    original = parrot.metadata.fetch('lifecycle')
    travel 1.week do
      assert_silent { sync_lifecycles }
      assert_equal original, parrot.reload.metadata.fetch('lifecycle')
    end
  end

  test 'a missing manual entry preserves prior data and allows other feeds to refresh' do
    unknown = registry('DEB', '99')
    unknown.update!(metadata: { distro: 'pureos', lifecycle: { rolling: false } })
    debian = registry('debian', '13')
    stub_feed('debian', ['13'])
    _, errors = capture_io { assert_equal 2, assert_raises(SystemExit) { sync_lifecycles }.status }
    assert_includes errors, "distro_lifecycles/#{unknown.name}"
    assert_equal({ 'rolling' => false }, unknown.reload.metadata['lifecycle'])
    assert_equal '2026-01-01', debian.reload.metadata.dig('lifecycle', 'release_date')
  end

  def with_manual_config
    with_registry_config do |path|
      path.write({}.to_yaml)
      yield path.dirname.join('distro_lifecycles.yml')
    end
  end

  test 'an invalid manual release keeps its previous metadata while another release syncs' do
    invalid = registry('deb', '11')
    invalid.update!(metadata: { distro: 'pureos', lifecycle: { support_end: '2028-09-01' } })
    previous = invalid.reload.metadata
    valid = registry('rpm', '24.03-LTS-SP2')
    valid.update!(metadata: { distro: 'openeuler' })
    entry = { 'source' => 'announcement', 'checked_at' => '2025-07-01T01:00:00+01:00',
              'release_date' => '2025-06-30', 'support_end' => '2026-04-24' }
    invalid_entries = [
      'invalid', entry.except('source'), entry.merge('source' => '  '), entry.merge('source' => 1),
      entry.merge('checked_at' => 'invalid'), entry.merge('checked_at' => '2099-01-01T00:00:00Z'),
      entry.except('support_end').merge('suport_end' => '2028-09-01'),
      entry.merge('release_date' => '2025-02-30'), entry.merge('support_end' => 'invalid'),
      entry.merge('support_end' => '2024-01-01'), entry.except('support_end').merge('release_date' => '2099-01-01')
    ]
    with_manual_config do |path|
      invalid_entries.each do |bad|
        path.write("pureos-11: #{bad.to_json}\nopeneuler-24.03-LTS-SP2: #{entry.to_json}\n")
        _, errors = capture_io { assert_equal 2, assert_raises(SystemExit) { sync_lifecycles }.status }
        assert_includes errors, 'distro_lifecycles/deb-11'
        assert_equal previous, invalid.reload.metadata
      end
    end
    assert_equal({
      'source' => 'announcement', 'checked_at' => '2025-07-01T00:00:00Z', 'rolling' => false,
      'release_date' => '2025-06-30', 'support_end' => '2026-04-24', 'extended_support_end' => nil
    }, valid.reload.metadata.fetch('lifecycle'))
  end

  test 'missing or ambiguous manual files leave prior data intact without blocking feeds' do
    manual = registry('deb', '7')
    manual.update!(metadata: { distro: 'parrot', lifecycle: { rolling: false } })
    previous = manual.reload.metadata
    devuan = registry('deb', '6')
    devuan.update!(metadata: { distro: 'devuan' })
    stub_feed('devuan', ['6'])
    entry = "parrot-7:\n  source: announcement\n  checked_at: '2025-01-01T00:00:00Z'\n"
    with_manual_config do |path|
      [nil, '[]', entry * 2, entry + "  source: replacement\n", entry + "  release_date: 2025-02-30\n"].each do |yaml|
        path.write(yaml) if yaml
        _, errors = capture_io { assert_equal 2, assert_raises(SystemExit) { sync_lifecycles }.status }
        assert_includes errors, 'distro_lifecycles'
        assert_equal previous, manual.reload.metadata
        assert_equal '2026-01-01', devuan.reload.metadata.dig('lifecycle', 'release_date')
      end
    end
  end

  test 'manual release errors and feed errors with the same name are reported separately' do
    Registry.create!(name: 'devuan', ecosystem: 'deb', version: '99', url: 'https://example.org/manual',
                     metadata: { distro: 'pureos' })
    registry('deb', '6').update!(metadata: { distro: 'devuan' })
    stub_feed('devuan', [])
    _, errors = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
    assert_includes errors, 'distro_lifecycles/devuan lifecycle'
    assert_includes errors, 'sync devuan lifecycle'
  end

  test 'unmapped and malformed distribution metadata are reported without blocking feeds or manual advisories' do
    unknown = registry('rpm', '1')
    unknown.update!(metadata: { distro: 'other' })
    registry('RPM', '2').update!(metadata: 'malformed')
    registry('deb', '1').update!(metadata: { distro: 'other' })
    registry('DEB', '2').update!(metadata: 'malformed')
    debian = registry('debian', '13')
    stub_feed('debian', ['13'])
    with_registry_config do |path|
      path.write({ unknown.name => { 'source' => 'manual', 'checked_at' => '2025-01-01T00:00:00Z' } }.to_yaml)
      _, errors = capture_io { assert_equal 2, assert_raises(SystemExit) { sync_lifecycles }.status }
      assert_includes errors, 'rpm/rpm-1'
      assert_includes errors, 'rpm/RPM-2'
      assert_includes errors, 'deb/deb-1'
      assert_includes errors, 'deb/DEB-2'
    end
    assert_equal 'read_only', unknown.reload.metadata.dig('lifecycle', 'status')
    assert_equal '2026-01-01', debian.reload.metadata.dig('lifecycle', 'release_date')
  end

  test 'a missing RHEL release keeps the previous UBI date and flags it once' do
    ubi = registry('rpm', '9')
    ubi.update!(metadata: { distro: 'ubi', lifecycle: { support_end: '2032-05-31' } })
    stub_feed('rhel', ['10'])
    assert_output('', /No release for rpm-9/) { sync_lifecycles }
    previous = ubi.reload.metadata.fetch('lifecycle')
    assert_equal '2032-05-31', previous['support_end']
    assert previous['missing_since']
    assert_silent { sync_lifecycles }
    assert_equal previous, ubi.reload.metadata['lifecycle']
  end

  test 'a RHEL outage preserves UBI and EPEL dates while other feeds refresh' do
    ubi = registry('RPM', '9')
    ubi.update!(metadata: { distro: 'ubi', lifecycle: { support_end: '2032-05-31' } })
    epel = registry('rpm', '10')
    epel.update!(metadata: { distro: 'epel', lifecycle: { support_end: '2035-05-31' } })
    fedora = registry('rpm', '44')
    fedora.update!(metadata: { distro: 'fedora' })
    stub_request(:get, DistroReleaseChecker.feed_url('rhel')).to_return(status: 503)
    stub_feed('fedora', ['44'])

    assert_output('', /rhel/) { assert_equal 2, assert_raises(SystemExit) { sync_lifecycles }.status }
    assert_equal '2032-05-31', ubi.reload.metadata.dig('lifecycle', 'support_end')
    assert_equal '2035-05-31', epel.reload.metadata.dig('lifecycle', 'support_end')
    assert_equal '2026-01-01', fedora.reload.metadata.dig('lifecycle', 'release_date')
  end

  test 'sync stores standard and extended support separately without replacing other registry metadata' do
    ubuntu = registry('Ubuntu', '24.04')
    ubuntu.update!(metadata: { 'import_coverage' => { 'state' => 'complete' } })
    url = DistroReleaseChecker.feed_url('ubuntu')
    release = { name: '24.04', releaseDate: '2024-04-25', eoasFrom: '2028-01-01',
                eolFrom: '2029-05-31', eoesFrom: '2034-04-25' }
    stub_request(:get, url).to_return(body: { result: { releases: [release] } }.to_json)
    sync_lifecycles
    snapshot = ubuntu.reload.metadata.fetch('lifecycle')
    assert_equal 'complete', ubuntu.metadata.dig('import_coverage', 'state')
    assert_equal '2024-04-25', snapshot['release_date']
    assert_equal '2029-05-31', snapshot['support_end']
    assert_equal '2034-04-25', snapshot['extended_support_end']
    assert_equal url, snapshot['source']
    assert_in_delta Time.current, Time.iso8601(snapshot['checked_at']), 2

    release[:eolFrom] = nil
    stub_request(:get, url).to_return(body: { result: { releases: [release] } }.to_json)
    sync_lifecycles
    assert_nil ubuntu.reload.metadata.fetch('lifecycle').fetch('support_end')
    assert_equal '2034-04-25', ubuntu.metadata.dig('lifecycle', 'extended_support_end')
  end

  test 'sync matches registry channels and major branches without guessing dates for unknown releases' do
    rolling = [registry('alpine', 'edge'), registry('nixpkgs', 'unstable'), registry('postmarketos', 'master')]
    alpine = registry('alpine', 'v3.25')
    legacy = registry('postmarketos', 'v23.12')
    freebsd = registry('freebsd', '15')
    pkgsrc = registry('pkgsrc', '11.1')
    stub_request(:get, DistroReleaseChecker.feed_url('freebsd')).to_return(body: { result: { releases: [
      { name: '15', releaseDate: '2025-12-02', eolFrom: '2029-12-31' },
      { name: '15.1', releaseDate: '2026-06-16', eolFrom: '2027-03-31' }
    ] } }.to_json)
    assert_output('', /No release for postmarketos-v23.12/) { sync_lifecycles }
    rolling.each { |row| assert_equal true, row.reload.metadata.dig('lifecycle', 'rolling') }
    assert_equal false, legacy.reload.metadata.dig('lifecycle', 'rolling')
    assert_nil legacy.metadata.dig('lifecycle', 'support_end')
    assert_equal '2026-01-01', alpine.reload.metadata.dig('lifecycle', 'release_date')
    assert_equal '2029-12-31', freebsd.reload.metadata.dig('lifecycle', 'support_end')
    assert_equal '2026-01-01', pkgsrc.reload.metadata.dig('lifecycle', 'release_date')
    assert_nil pkgsrc.metadata.dig('lifecycle', 'support_end')
    assert_requested :get, DistroReleaseChecker.feed_url('alpine'), times: 1
  end

  test 'a future release remains a numbered channel with unknown dates' do
    registry = registry('alpine', 'v3.26')
    url = DistroReleaseChecker.feed_url('alpine')
    releases = [{ name: '3.25', releaseDate: '2026-01-01' }, { name: '3.26', releaseDate: '2099-01-01' }]
    stub_request(:get, url).to_return(body: { result: { releases: releases } }.to_json)
    assert_output('', /No release for alpine-v3.26/) { sync_lifecycles }
    assert_silent { sync_lifecycles }
    snapshot = registry.reload.metadata.fetch('lifecycle')
    assert_equal false, snapshot['rolling']
    assert_nil snapshot.fetch('release_date')
    assert_equal url, snapshot['source']
    assert_in_delta Time.current, Time.iso8601(snapshot['checked_at']), 2
  end

  test 'a malformed support date leaves the entire previous feed intact' do
    ubuntu = registry('ubuntu', '26.10')
    older = registry('ubuntu', '20.10')
    sync_lifecycles
    previous = [ubuntu, older].map { |row| row.reload.metadata }
    releases = [
      { name: '26.10', releaseDate: '2026-10-15', eolFrom: '2027-07-15' },
      { name: '20.10', releaseDate: '2020-10-22', eolFrom: 'invalid' }
    ]
    stub_request(:get, DistroReleaseChecker.feed_url('ubuntu')).to_return(body: { result: { releases: releases } }.to_json)
    _, error = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
    assert_includes error, 'ubuntu'
    assert_equal previous, [ubuntu, older].map { |row| row.reload.metadata }
  end

  test 'a missing release or failed feed retains its last success and other feeds still run' do
    debian = registry('debian', '13')
    sync_lifecycles
    previous = debian.reload.metadata.fetch('lifecycle')
    stub_feed('debian', ['12'])
    assert_output('', /No release for debian-13/) { sync_lifecycles }
    missing = debian.reload.metadata.fetch('lifecycle')
    assert_equal previous, missing.except('missing_since')
    assert_predicate missing['missing_since'], :present?
    assert_silent { sync_lifecycles }

    nix = registry('nixpkgs', '26.05')
    stub_request(:get, DistroReleaseChecker.feed_url('debian')).to_return(status: 503)
    _, error = capture_io { assert_raises(SystemExit) { sync_lifecycles } }
    assert_includes error, 'debian'
    assert_equal missing, debian.reload.metadata['lifecycle']
    assert_equal '2026-01-01', nix.reload.metadata.dig('lifecycle', 'release_date')

    stub_feed('debian', ['13'])
    assert_silent { sync_lifecycles }
    refute debian.reload.metadata['lifecycle'].key?('missing_since')
    stub_feed('debian', ['12'])
    assert_output('', /No release for debian-13/) { sync_lifecycles }
  end

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('distro:check_releases')
    {
      'alpine' => %w[3.25 3.24 3.2], 'nura' => %w[26.12 26.06], 'nixos' => %w[26.11 26.05],
      'ubuntu' => %w[26.10 20.10], 'debian' => %w[13], 'freebsd' => %w[14.5 15.1],
      'netbsd' => %w[10 11], 'openbsd' => %w[8.0]
    }.each { |product, versions| stub_feed(product, versions) }
  end

  test 'current seeds cover published releases within the tracked range' do
    assert_output(/All tracked distro releases are seeded/) { assert_equal 0, check_releases }
  end

  test 'reports missing releases and skips future releases and release candidates' do
    releases = [
      { name: '3.27', releaseDate: '2099-01-01' },
      { name: '3.26', releaseDate: '2026-01-01' }
    ]
    stub_request(:get, 'https://endoflife.date/api/v1/products/alpine/')
      .to_return(body: { result: { releases: releases } }.to_json)
    stub_feed('freebsd', %w[17.0-rc1 16.1 16.0 15.2])
    out, = capture_io { assert_equal 1, check_releases }
    assert_includes out, '- [ ] alpine `3.26` ([release feed](https://endoflife.date/api/v1/products/alpine/))'
    assert_includes out, '- [ ] freebsd `16`'
    refute_includes out, '3.27'
  end

  test 'feed errors alone leave the issue body empty' do
    stub_feed('alpine', [])
    out, err = capture_io { assert_equal 2, check_releases }
    assert_empty out
    assert_includes err, 'Could not check alpine'
  end

  test 'feed errors are distinct from missing releases and other feeds still run' do
    stub_feed('alpine', [])
    stub_request(:get, 'https://endoflife.date/api/v1/products/nixos/').to_return(status: 503)
    stub_feed('openbsd', %w[8.1])
    out, err = capture_io { assert_equal 2, check_releases }
    assert_includes err, 'Could not check alpine'
    assert_includes err, 'Could not check nixpkgs'
    assert_includes out, '- [ ] openbsd `8.1`'
  end
end
