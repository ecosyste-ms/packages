require "test_helper"

class RetryVersionDependenciesWorkerTest < ActiveSupport::TestCase
  setup { [RetryVersionDependenciesWorker, RetryCargoDependenciesWorker].each(&:clear) }
  teardown { [RetryVersionDependenciesWorker, RetryCargoDependenciesWorker].each(&:clear) }

  test 'CRAN retries a missing source and imports its dependencies once' do
    registry = Registry.create!(name: 'cran.r-project.org', url: 'https://cran.r-project.org', ecosystem: 'cran')
    page = file_fixture('cran/index.html').read.gsub('0.1-1', '2.1.0')
    stub_request(:get, 'https://cran.r-project.org/web/packages/ggroups/index.html').to_return(body: page)
    stub_request(:get, 'https://cranlogs.r-pkg.org/downloads/total/last-month/ggroups').to_return(body: '[]')
    stub_request(:get, 'https://cran.r-project.org/src/contrib/Archive/ggroups/').to_return(body: '<table></table>')
    url = 'https://cran.r-project.org/src/contrib/ggroups_2.1.0.tar.gz'
    stub_request(:get, url).to_return({ status: 404 }, { body: file_fixture('cran/ggroups_2.1.0.tar.gz') })
    stub_request(:get, 'https://cran.r-project.org/src/contrib/Archive/ggroups/ggroups_2.1.0.tar.gz').to_return(status: 404)

    SyncPackageWorker.new.perform(registry.id, 'ggroups', true)
    version = registry.packages.sole.versions.sole
    args = RetryVersionDependenciesWorker.jobs.sole.fetch('args')
    assert_equal [registry.id, version.id], args
    2.times { RetryVersionDependenciesWorker.new.perform(*args) }
    assert_equal %w[doParallel foreach], version.dependencies.pluck(:package_name).sort
    assert_requested :get, url, times: 2
  end

  test 'PyPI sync checks wheels only for new releases and still imports older JSON requirements' do
    registry = stub_wheel_sync
    package = registry.packages.create!(name: 'client', ecosystem: 'pypi')
    old = package.versions.create!(number: '1.0')
    package.versions.create!(number: '2.0')
    stub_request(:get, 'https://pypi.org/pypi/client/1.0/json').to_return(body: { info: { requires_dist: ['pytest'] } }.to_json)
    body = "Name: client\nVersion: 3.0\nRequires-Dist: pillow"
    url = 'https://files.pythonhosted.org/packages/client-3.0-py3-none-any.whl'
    old_url = url.sub('3.0', '2.0')
    index = { files: [old_url, url].map { |file| { url: file, 'core-metadata' => { sha256: Digest::SHA256.hexdigest(body) } } } }
    stub_request(:get, 'https://pypi.org/simple/client/').to_return(body: index.to_json)
    stub_request(:get, "#{old_url}.metadata").to_return(body: body)
    stub_request(:get, "#{url}.metadata").to_return(body: body)

    SyncPackageWorker.new.perform(registry.id, 'client', true)
    assert_equal 'pytest', old.reload.dependencies.sole.package_name
    assert_equal 'pillow', package.versions.find_by!(number: '3.0').dependencies.sole.package_name
    assert_requested :get, 'https://pypi.org/simple/client/', times: 1
    assert_requested :get, %r{files\.pythonhosted\.org/}, times: 1
    assert_empty RetryVersionDependenciesWorker.jobs
  end

  test 'PyPI sync shares one failed index request and preserves retries for each new release' do
    registry = stub_wheel_sync
    stub_request(:get, 'https://pypi.org/simple/client/').to_return(status: 503)
    SyncPackageWorker.new.perform(registry.id, 'client', true)

    assert_requested :get, 'https://pypi.org/simple/client/', times: 1
    assert_equal 3, RetryVersionDependenciesWorker.jobs.size
    assert_equal registry.packages.sole.versions.ids.sort, RetryVersionDependenciesWorker.jobs.map { |job| job['args'].last }.sort
  end

  def stub_wheel_sync
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    releases = %w[1.0 2.0 3.0].to_h do |version|
      url = "https://files.pythonhosted.org/packages/client-#{version}-py3-none-any.whl"
      files = [{ url: url, packagetype: 'bdist_wheel', upload_time: '2026-01-01', digests: { sha256: 'abc' } }]
      stub_request(:get, "https://pypi.org/pypi/client/#{version}/json").to_return(body: { info: {}, urls: files }.to_json)
      [version, files]
    end
    stub_request(:get, 'https://pypi.org/pypi/client/json').to_return(body: { info: { name: 'client' }, releases: releases }.to_json)
    stub_request(:get, 'https://pypistats.org/api/packages/client/recent').to_return(body: '{}')
    registry
  end

  test 'PyPI retries recover matching wheel requirements once per metadata digest' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'some_package', ecosystem: 'pypi')
    version = package.versions.create!(number: '1.0')
    headers = "Name: Some-Package\r\nVersion: 1.0\r\nRequires-Dist: pillow (>=6.2.0)\r\nRequires-Dist: typing;\r\n python_version < '3.5'\r\n"
    bodies = [headers, headers, "#{headers}Summary: Linux build\r\n\r\nRequires-Dist: ignored"]
    urls = stub_wheels(bodies)
    stub_request(:get, "#{urls.first}.metadata").to_return(body: headers)
    stub_request(:get, "#{urls.last}.metadata").to_return(body: bodies.last)

    2.times { RetryVersionDependenciesWorker.new.perform(registry.id, version.id) }
    assert_equal [['pillow', '>=6.2.0', 'runtime'], ['typing', '*', "python_version < '3.5'"]],
                 version.reload.dependencies.order(:package_name).pluck(:package_name, :requirements, :kind)
    assert_requested :get, "#{urls.first}.metadata", times: 1
    assert_not_requested :get, "#{urls.second}.metadata"
  end

  test 'PyPI skips conflicting, unavailable or mismatched wheel metadata' do
    importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
    body = "Name: some_package\nVersion: 1.0\nRequires-Dist: python-dateutil"
    other = "#{body} (>=2)"
    urls = stub_wheels([body, other])
    stub_request(:get, "#{urls.first}.metadata").to_return(body: body)
    stub_request(:get, "#{urls.last}.metadata").to_return({ body: other }, { status: 404 }, { body: body })
    2.times { assert_empty importer.dependencies_metadata('some_package', '1.0', nil) }
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('some_package', '1.0', nil) }
    assert_requested :get, 'https://pypi.org/simple/some-package/', times: 1
  end

  test 'PyPI respects Retry-After on wheel lookups' do
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
    url = stub_wheels(['metadata']).first
    stub_request(:get, "#{url}.metadata").to_return(status: 429, headers: { 'Retry-After' => '900' })
    2.times do
      error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('some_package', '1.0', nil) }
      assert_includes ignored, error.class.name
      assert_operator error.retry_after, :>=, 898
    end
    assert_requested :get, "#{url}.metadata", times: 1
    stub_request(:get, 'https://pypi.org/pypi/some_package/2.0/json').to_return(body: { info: { requires_dist: ['pytest'] } }.to_json)
    assert_equal 'pytest', importer.dependencies_metadata('some_package', '2.0', nil).sole[:package_name]
  end

  test 'only rate limits are ignored when PyPI pauses requests across releases' do
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    [429, 503].each do |status|
      importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
      name = "client#{status}"
      request = stub_request(:get, "https://pypi.org/pypi/#{name}/1.0/json")
        .to_return(status: status, headers: { 'Retry-After' => '900' })
      %w[1.0 2.0].each do |version|
        error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata(name, version, nil) }
        assert_equal status == 429, ignored.include?(error.class.name)
        assert_operator error.retry_after, :>=, 898
      end
      assert_requested request, times: 1
    end
  end

  test 'PyPI ignores invalid UTF-8 and wheel metadata for another release' do
    ["Name: Some-Package\nVersion: 1.0\nRequires-Dist: pillow\xFF".b,
     "Name: Other\nVersion: 1.0\nRequires-Dist: pillow",
     "Name: Some-Package\nVersion: 1.0.0\nRequires-Dist: pillow"].each do |body|
      importer = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi').ecosystem_instance
      url = stub_wheels([body]).first
      stub_request(:get, "#{url}.metadata").to_return(body: body)
      assert_empty importer.dependencies_metadata('some_package', '1.0', nil)
    end
  end

  def stub_wheels(bodies)
    urls = bodies.each_index.map { |i| "https://files.pythonhosted.org/packages/aa/bb/some_package-1.0-cp3#{i}-none-any.whl" }
    files = urls.map { |url| { url: url, packagetype: 'bdist_wheel' } }
    index = urls.zip(bodies).map { |url, body| { url: url, 'core-metadata' => { sha256: Digest::SHA256.hexdigest(body) } } }
    stub_request(:get, 'https://pypi.org/pypi/some_package/1.0/json').to_return(body: { info: { requires_dist: nil }, urls: files }.to_json)
    stub_request(:get, 'https://pypi.org/simple/some-package/').with(headers: { 'Accept' => 'application/vnd.pypi.simple.v1+json' })
      .to_return(body: { files: index }.to_json)
    urls
  end

  def stub_cargo_sync
    Ecosystem::Cargo.any_instance.stubs(:sleep)
    registry = Registry.create!(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    url = 'https://crates.io/api/v1/crates/parameters_lib'
    stub_request(:get, "#{url}?include=keywords,categories").to_return(body: file_fixture('cargo/parameters_lib'))
    stub_request(:get, "#{url}/versions?per_page=100&sort=date").to_return(body: file_fixture('cargo/parameters_lib_versions'))
    [registry, url, 'https://index.crates.io/pa/ra/parameters_lib']
  end

  test 'Cargo skips a stored release absent from both sources but retries a listed release missing from the index' do
    registry, _, index = stub_cargo_sync
    package = registry.packages.create!(name: 'parameters_lib', ecosystem: 'cargo')
    old = package.versions.create!(number: '0.0.1', registry_id: registry.id)
    releases = %w[0.1.0-dev.1 0.1.0-dev.2 0.2.2].map do |number|
      { name: package.name, vers: number, deps: [] }.to_json
    end
    stub_request(:get, index).to_return(body: releases.join("\n"))

    SyncPackageWorker.new.perform(registry.id, package.name, true)

    assert_empty old.reload.dependencies
    listed = package.versions.find_by!(number: '0.1.0')
    assert_equal [[registry.id, listed.id]], RetryVersionDependenciesWorker.jobs.pluck('args')
    assert_requested :get, index, times: 1
  end

  test 'Cargo remembers unlisted releases after an index outage and still imports recovered entries' do
    registry, _, index = stub_cargo_sync
    package = registry.packages.create!(name: 'parameters_lib', ecosystem: 'cargo')
    %w[0.0.1 0.0.2].each { |number| package.versions.create!(number: number, registry_id: registry.id) }
    releases = %w[0.1.0-dev.1 0.1.0-dev.2 0.2.2].map { |number| { name: package.name, vers: number, deps: [] } }
    releases << { name: package.name, vers: '0.0.2', deps: [{ name: 'regex', req: '^1' }] }
    stub_request(:get, index).to_return({ status: 503 }, { body: releases.map(&:to_json).join("\n") })

    SyncPackageWorker.new.perform(registry.id, package.name, true)
    RetryCargoDependenciesWorker.new.perform(*RetryCargoDependenciesWorker.jobs.sole.fetch('args'))

    assert_equal ['regex'], package.versions.find_by!(number: '0.0.2').dependencies.pluck(:package_name)
    assert_equal [[registry.id, package.versions.find_by!(number: '0.1.0').id]], RetryVersionDependenciesWorker.jobs.pluck('args')
  end

  test 'Cargo rejects a version list with missing numbers before importing' do
    registry, url, index = stub_cargo_sync
    stub_request(:get, "#{url}/versions?per_page=100&sort=date").to_return(body: { versions: [{num: '1.0.0'}, {}] }.to_json)
    assert_raises(Ecosystem::Cargo::VersionsUnavailable) { SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true) }
    assert_not_requested :get, index
  end

  test 'an absent Cargo index does not enqueue dependency retries' do
    registry, _, index = stub_cargo_sync
    stub_request(:get, index).to_return(status: 404)
    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)

    assert_equal 4, registry.packages.sole.versions.count
    assert_requested :get, index, times: 1
    assert_empty RetryVersionDependenciesWorker.jobs
    assert_empty RetryCargoDependenciesWorker.jobs
  end

  test 'an unreadable Cargo index queues one retry for the whole crate' do
    registry, _, index = stub_cargo_sync
    stub_request(:get, index).to_return(body: '<html>Service unavailable</html>')
    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)

    assert_requested :get, index, times: 1
    assert_empty RetryVersionDependenciesWorker.jobs
    assert_equal [registry.id, registry.packages.sole.id], RetryCargoDependenciesWorker.jobs.sole.fetch('args')
  end

  test 'a failed Cargo index retries once per crate and recovers missing dependencies' do
    registry, url, index = stub_cargo_sync
    dep = { name: 'regex', req: '^1.5.0', optional: false }
    rows = %w[0.1.0-dev.1 0.1.0-dev.2 0.1.0 0.2.2].map do |version|
      { name: 'parameters_lib', vers: version, deps: [dep] }.to_json
    end
    stub_request(:get, index).to_return(
      { status: 503, headers: { 'Retry-After' => '900' } },
      { status: 429, headers: { 'Retry-After' => '1200' } },
      { body: rows.join("\n") }
    )
    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)
    package = registry.packages.sole
    assert_requested :get, index, times: 1
    assert_empty RetryVersionDependenciesWorker.jobs
    job = RetryCargoDependenciesWorker.jobs.sole
    assert_equal [registry.id, package.id], job['args']
    assert_operator job['at'], :>=, 898.seconds.from_now.to_f
    worker = RetryCargoDependenciesWorker.new
    error = assert_raises(Ecosystem::Cargo::IndexUnavailable) { worker.perform(*job['args']) }
    ignored = YAML.load_file(Rails.root.join('config/appsignal.yml')).fetch('production').fetch('ignore_errors')
    assert_includes ignored, error.class.name
    assert_not_includes ignored, Ecosystem::Cargo::IndexUnavailable.name
    assert_operator RetryCargoDependenciesWorker.sidekiq_retry_in_block.call(0, error), :>=, 1198
    2.times { worker.perform(*job['args']) }
    assert_equal [['regex', 'normal']] * 4, Dependency.where(version_id: package.versions.select(:id)).pluck(:package_name, :kind)
    assert_requested :get, index, times: 3
    assert_requested :get, "#{url}/versions?per_page=100&sort=date", times: 1
  end

  test 'a failed Cargo dependency request retries only that release and preserves sibling imports' do
    registry, url, index = stub_cargo_sync
    dep = { name: 'pattern', package: 'regex', req: '^1.5.0', kind: 'normal', optional: false }
    releases = %w[0.1.0-dev.1 0.1.0-dev.2 0.2.2].map do |version|
      { name: 'parameters_lib', vers: version, deps: version == '0.2.2' ? [dep] : [] }.to_json
    end
    stub_request(:get, index).to_return(
      { body: releases.join("\n") },
      { status: 429, headers: { 'Retry-After' => 15.minutes.from_now.httpdate } },
      { body: { name: 'parameters_lib', vers: '0.1.0', deps: [dep] }.to_json }
    )

    SyncPackageWorker.new.perform(registry.id, 'parameters_lib', true)
    assert_requested :get, index, times: 1
    package = registry.packages.find_by!(name: 'parameters_lib')
    version = package.versions.find_by!(number: '0.1.0')
    assert_empty version.dependencies
    assert_equal ['regex'], package.versions.find_by!(number: '0.2.2').dependencies.pluck(:package_name)
    assert_equal [[registry.id, version.id]], RetryVersionDependenciesWorker.jobs.pluck('args')

    worker = RetryVersionDependenciesWorker.new
    error = assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    backoff = RetryVersionDependenciesWorker.sidekiq_retry_in_block
    assert_operator backoff.call(0, error), :>=, 898
    assert_operator backoff.call(4, error), :>=, 2.hours.to_i
    2.times { worker.perform(registry.id, version.id) }
    assert_equal [['regex', '^1.5.0']], version.reload.dependencies.pluck(:package_name, :requirements)
    assert_requested :get, index, times: 3
    assert_requested :get, "#{url}/versions?per_page=100&sort=date", times: 1
  end

  test 'PyPI pauses the import after rate limiting and defers both dependency fetches' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    release = [{ upload_time: '2026-01-01', digests: { sha256: 'abc' } }]
    metadata = { info: { name: 'client' }, releases: { '1.0' => release, '2.0' => release } }
    stub_request(:get, 'https://pypi.org/pypi/client/json').to_return(body: metadata.to_json)
    stub_request(:get, 'https://pypistats.org/api/packages/client/recent').to_return(body: '{}')
    versions = %r{https://pypi.org/pypi/client/[^/]+/json}
    stub_request(:get, versions).to_return(status: 429, headers: { 'Retry-After' => '900' })
    earliest = 15.minutes.from_now.to_f
    SyncPackageWorker.new.perform(registry.id, 'client', true)

    assert_requested :get, versions, times: 1
    jobs = RetryVersionDependenciesWorker.jobs
    assert_equal registry.packages.sole.versions.ids.sort, jobs.map { |job| job['args'].last }.sort
    assert_equal 2, jobs.length
    jobs.each { |job| assert_operator job['at'], :>=, earliest }
  end

  test 'PyPI shares failed lookups but retries only transient errors' do
    registry = Registry.new(url: 'https://pypi.org', ecosystem: 'pypi')
    importer = registry.ecosystem_instance
    url = 'https://pypi.org/pypi/client/1.0/json'
    stub_request(:get, url).to_return({ status: 503 }, { status: 404 })
    assert_nil importer.version_licenses('client', '1.0')
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { importer.dependencies_metadata('client', '1.0', nil) }
    importer.clear_version_cache
    assert_nil importer.version_licenses('client', '1.0')
    assert_empty importer.dependencies_metadata('client', '1.0', nil)
    assert_requested :get, url, times: 2
    assert_nil importer.version_licenses('client', "bad\x00version")
  end

  test 'PyPI retries link extras to the base package' do
    registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'pypi')
    target = registry.packages.create!(name: 'requests', ecosystem: 'pypi')
    package = registry.packages.create!(name: 'client', ecosystem: 'pypi')
    version = package.versions.create!(number: '1.0')
    stub_request(:get, 'https://pypi.org/pypi/client/1.0/json').to_return(
      { body: '{"message":"Unavailable"}' },
      { body: '{"info":{"requires_dist":["requests[socks]>=2"]}}' }
    )
    worker = RetryVersionDependenciesWorker.new
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    worker.perform(registry.id, version.id)
    assert_equal target.id, version.dependencies.sole.package_id
  end

  test 'RubyGems sync and retry keep native dependencies separate from the ruby build' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    root = 'https://rubygems.org/api'
    stub_request(:get, "#{root}/v1/gems/nokogiri.json").to_return(body: { name: 'nokogiri' }.to_json)
    platform = 'x86_64-linux-musl'
    builds = ['ruby', platform].map { |p| { number: '1.20.0', platform: p, sha: 'abc', created_at: '2026-12-26' } }
    stub_request(:get, "#{root}/v1/versions/nokogiri.json").to_return(body: builds.to_json)
    url = "#{root}/v2/rubygems/nokogiri/versions/1.20.0.json"
    response = lambda do |p, dep|
      { platform: p, dependencies: { development: [], runtime: [{ name: dep, requirements: '>= 0' }] } }.to_json
    end
    ruby = response.call('ruby', 'mini_portile2')
    stub_request(:get, "#{url}?platform=ruby").to_return(body: ruby)
    stub_request(:get, "#{url}?platform=#{platform}").to_return({ body: ruby }, { body: response.call(platform, 'racc') })

    SyncPackageWorker.new.perform(registry.id, 'nokogiri', true)
    versions = registry.packages.sole.versions
    assert_equal 'mini_portile2', versions.find_by!(number: '1.20.0').dependencies.sole.package_name
    native = versions.find_by!(number: "1.20.0-#{platform}")
    assert_empty native.dependencies
    assert_equal [registry.id, native.id], RetryVersionDependenciesWorker.jobs.sole['args']
    RetryVersionDependenciesWorker.new.perform(registry.id, native.id)
    assert_equal 'racc', native.reload.dependencies.sole.package_name
  end

  test 'RubyGems retries use the ruby build when gem metadata overwrote the platform' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    package = registry.packages.create!(name: 'rubystats', ecosystem: 'rubygems')
    version = package.versions.create!(number: '0.3.0', metadata: { platform: 'bogus' })
    stub_request(:get, 'https://rubygems.org/api/v2/rubygems/rubystats/versions/0.3.0.json?platform=ruby')
      .to_return(body: file_fixture('rubygems/0.3.0.json'))

    RetryVersionDependenciesWorker.new.perform(registry.id, version.id)
    assert_equal %w[hoe minitest], version.reload.dependencies.order(:package_name).pluck(:package_name)
  end

  test 'RubyGems retries skip deleted releases and unrelated registries' do
    registry = Registry.create!(name: 'rubygems.org', url: 'https://rubygems.org', ecosystem: 'rubygems')
    package = registry.packages.create!(name: 'nokogiri', ecosystem: 'rubygems')
    version = package.versions.create!(number: '0.3.0')
    url = 'https://rubygems.org/api/v2/rubygems/nokogiri/versions/0.3.0.json?platform=ruby'
    stub_request(:get, url).to_return({ status: 503 }, { body: file_fixture('rubygems/0.3.0.json') })
    worker = RetryVersionDependenciesWorker.new
    worker.perform(registry.id + 1, version.id)
    assert_raises(Ecosystem::Base::DependenciesUnavailable) { worker.perform(registry.id, version.id) }
    worker.perform(registry.id, version.id)
    assert_equal %w[hoe minitest], version.dependencies.order(:package_name).pluck(:package_name)
    version.destroy!
    worker.perform(registry.id, version.id)
    assert_requested :get, url, times: 2
  end
end
