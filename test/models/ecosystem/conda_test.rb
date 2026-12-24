require "test_helper"
require 'support/conda_index_helper'

class CondaTest < ActiveSupport::TestCase
  include CondaIndexHelper
  setup do
    @registry = Registry.new(default: true, name: 'Conda.org', url: 'https://anaconda.org/anaconda', ecosystem: 'conda', metadata: {'kind' => 'anaconda', 'key' => 'Main', 'api' => 'https://repo.ananconda.com'})
    @registry2 = Registry.new(default: true, name: 'conda-forge.org', url: 'https://conda-forge.org/', ecosystem: 'conda', metadata: {'kind' => 'conda-forge', 'key' => 'CondaForge', 'api' => 'https://conda.anaconda.org'})
    @ecosystem = Ecosystem::Conda.new(@registry)
    @ecosystem2 = Ecosystem::Conda.new(@registry2)
    @package = Package.new(ecosystem: 'conda', name: 'aiofiles')
    @package2 = @registry2.packages.build(ecosystem: 'conda', name: 'aiofiles')
    @version = @package.versions.build(number: '22.1.0', metadata: {'download_url' => 'https://anaconda.org/anaconda/aiofiles/22.1.0/download/linux-64/aiofiles-22.1.0-py_0.tar.bz2'})
    @version2 = @package2.versions.build(number: '22.1.0', metadata: {'download_url' => 'https://anaconda.org/conda-forge/aiofiles/22.1.0/download/linux-64/aiofiles-22.1.0-py_0.tar.bz2'})
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://anaconda.org/anaconda/aiofiles'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://anaconda.org/anaconda/aiofiles'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, "https://anaconda.org/anaconda/aiofiles/22.1.0/download/linux-64/aiofiles-22.1.0-py_0.tar.bz2"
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
    assert_equal install_command, 'conda install -c anaconda aiofiles'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'conda install -c anaconda aiofiles=22.1.0'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://anaconda.org/anaconda/aiofiles"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:conda/aiofiles'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:conda/aiofiles@22.1.0'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_main
    all_package_names = @ecosystem.all_package_names
    assert_equal ['aiofiles'], all_package_names
  end

  test 'status checks only read the channel and fall back to the package page on outage' do
    registry = Registry.create!(@registry.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    key = "#{registry.ecosystem_instance.index.snapshot_key}:channel"
    package = registry.packages.create!(name: 'aiofiles', ecosystem: 'conda', status: 'removed')
    url = 'https://repo.anaconda.com/pkgs/main/channeldata.json'
    stub_request(:get, url).to_return(body: '{"packages":{"aiofiles":{}}}')
    CheckPackageStatusWorker.new.perform(registry.id, package.id)
    assert_equal 'active', package.reload[:status]
    REDIS.del(key)
    stub_request(:get, url).to_return(status: 503)
    stub_request(:get, 'https://anaconda.org/anaconda/aiofiles').to_return(status: 404)
    CheckPackageStatusWorker.new.perform(registry.id, package.id)
    assert_equal 'removed', package.reload.status
    assert_not_requested :get, %r{/repodata\.json\.zst}
  ensure
    REDIS.del(key) if key
  end

  test 'version refresh preserves the release date and known checksum when repodata omits it' do
    registry = Registry.create!(@registry.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    stub_main
    stub_request(:get, 'https://api.anaconda.org/package/anaconda/aiofiles').to_return(body: '{}')
    package = registry.sync_package('aiofiles')
    version = package.versions.find_by!(number: '0.3.2')
    record = { name: 'aiofiles', version: '0.3.2', timestamp: 1742216960, depends: ['python >=3.9'] }
    body = { packages: { 'aiofiles-0.3.2-py35_0.tar.bz2' => record } }
    stub_request(:get, 'https://repo.anaconda.com/pkgs/main/linux-32/repodata.json.zst')
      .to_return(body: compressed(body.to_json))
    UpdateVersionsWorker.new.perform(package.id)
    assert_equal Time.at(1522782297), version.reload.registry_published_at
    assert_equal "sha256-#{'a' * 64}", version.integrity
    assert_equal '>=3.9', version.dependencies.sole.requirements
    rebuilt = { 'packages.conda' => { 'aiofiles-0.3.2-py35_1.conda' => record.merge(build_number: 1) } }
    stub_request(:get, 'https://repo.anaconda.com/pkgs/main/linux-32/repodata.json.zst')
      .to_return(body: compressed(rebuilt.to_json))
    UpdateVersionsWorker.new.perform(package.id)
    assert_nil version.reload.integrity
    assert_equal Time.at(1522782297), version.registry_published_at
    assert_not_requested :get, 'https://repo.anaconda.com/pkgs/main/linux-64/repodata.json.zst'
  ensure
    REDIS.del("#{registry.ecosystem_instance.index.snapshot_key}:channel") if registry
  end

  test 'failure preparing the Main batch does not block the next registry' do
    main = Registry.create!(@registry.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    forge = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    stub_main
    stub_request(:get, 'https://repo.anaconda.com/pkgs/main/linux-64/repodata.json.zst').to_return(status: 503)
    stub_forge('example', nil)
    stub_request(:get, 'https://api.anaconda.org/package/conda-forge/example').to_return(body: '{}')
    Registry.sync_all_missing_packages_async
    assert_empty main.packages
    assert_equal ['example'], forge.packages.pluck(:name)
  ensure
    [main, forge].compact.each { |reg| REDIS.del("#{reg.ecosystem_instance.index.snapshot_key}:channel") }
  end

  test 'the scheduled sync compares shards, retries failed queues and imports new versions' do
    registry = Registry.create!(name: 'conda-forge.org', ecosystem: 'conda', url: 'https://conda-forge.org',
                                metadata: { key: 'CondaForge', kind: 'conda-forge' })
    key = registry.ecosystem_instance.index.snapshot_key
    stub_forge('example', 'https://github.com/example/example')
    Rails.logger.expects(:warn).with(regexp_matches(/Missing Conda checkpoint for conda-forge/))
    registry.sync_recently_updated_packages_async
    Rails.logger.unstub(:warn)
    assert_empty SyncCondaPackagesWorker.jobs
    previous = REDIS.get(key)
    assert_predicate previous, :present?

    stub_forge('example', 'https://github.com/example/example', version: '1.0')
    SyncCondaPackagesWorker.expects(:perform_async).with(registry.id, ['example'], anything).returns(nil)
    assert_raises(RuntimeError) { registry.sync_recently_updated_packages_async }
    assert_equal previous, REDIS.get(key)
    SyncCondaPackagesWorker.unstub(:perform_async)

    Registry.find(registry.id).sync_recently_updated_packages_async
    digest = Digest::SHA256.hexdigest(REDIS.get(key))
    assert_equal [[registry.id, ['example'], digest]], SyncCondaPackagesWorker.jobs.pluck('args')
    stub_request(:get, 'https://api.anaconda.org/package/conda-forge/example').to_return(body: '{"ndownloads":12}')
    stub_request(:get, %r{/repodata_shards.msgpack.zst}).to_return(status: 503)
    SyncCondaPackagesWorker.drain
    SyncCondaPackagesWorker.new.perform(registry.id, ['example'], digest)
    assert_requested :get, 'https://conda.anaconda.org/conda-forge/channeldata.json', times: 1
    package = registry.packages.find_by!(name: 'example')
    assert_equal 12, package.downloads
    assert_equal "sha256-#{Digest::SHA256.hexdigest('example-1.0-py_0.conda')}", package.versions.sole.integrity
    assert_equal ['python'], package.versions.find_by!(number: '1.0').dependencies.pluck(:package_name)

    url = 'https://conda.anaconda.org/conda-forge/noarch/repodata_shards.msgpack.zst'
    stub_forge('example', 'https://github.com/example/example', version: '1.0')
    stub_request(:get, url).with(headers: { 'If-None-Match' => '1.0' }).to_return(status: 304)
    Registry.find(registry.id).sync_recently_updated_packages_async
    assert_empty SyncCondaPackagesWorker.jobs
    checkpoint = REDIS.get(key)
    stub_request(:get, url).to_return(status: 503)
    assert_raises(RuntimeError) { Registry.find(registry.id).sync_recently_updated_packages_async }
    assert_equal checkpoint, REDIS.get(key)
  ensure
    REDIS.del(key, "#{key}:channel") if key
    SyncCondaPackagesWorker.clear
  end

  test 'a shard with the wrong digest cannot create a package' do
    registry = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    stub_forge('example', nil)
    stub_request(:get, %r{/noarch/[a-f0-9]{64}\.msgpack\.zst}).to_return(body: 'corrupt')
    error = assert_raises(RuntimeError) { registry.sync_package('example') }
    assert_match(/Bad Conda shard/, error.message)
    assert_empty registry.packages
  end

  test 'an oversized shard index cannot create a package' do
    registry = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    stub_forge('example', nil)
    oversized = compressed(('a' * (Ecosystem::Conda::Index::MAX_MSGPACK_BYTES + 1)).to_msgpack)
    stub_request(:get, 'https://conda.anaconda.org/conda-forge/noarch/repodata_shards.msgpack.zst').to_return(body: oversized)
    error = assert_raises(RuntimeError) { registry.sync_package('example') }
    assert_match(/too large/, error.message)
    assert_empty registry.packages
  end

  test 'a worker that starts before the checkpoint reads the new shard index' do
    registry = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    key = registry.ecosystem_instance.index.snapshot_key
    stub_forge('example', nil)
    registry.sync_recently_updated_packages_async
    stub_forge('example', nil, version: '2.0')
    stub_request(:get, 'https://api.anaconda.org/package/conda-forge/example').to_return(body: '{}')
    SyncCondaPackagesWorker.new.perform(registry.id, ['example'], 'different-checkpoint')
    assert_equal ['2.0'], registry.packages.sole.versions.pluck(:number)
  ensure
    REDIS.del(key, "#{key}:channel") if key
  end

  test 'Main queues a changed dependency in an existing build without replaying the whole registry' do
    registry = Registry.create!(@registry.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    key = registry.ecosystem_instance.index.snapshot_key
    stub_main
    stub_request(:get, 'https://api.anaconda.org/package/anaconda/aiofiles').to_return(body: '{}')
    package = registry.sync_package('aiofiles')
    version = package.versions.find_by!(number: '0.3.2')
    version.update_columns(integrity: nil, metadata: { 'other' => 'preserved' })
    assert_equal '>=3.5,<3.6.0a0', version.dependencies.sole.requirements
    registry.sync_recently_updated_packages_async
    registry.sync_recently_updated_packages_async
    assert_empty SyncCondaPackagesWorker.jobs

    url = 'https://repo.anaconda.com/pkgs/main/linux-32/repodata.json.zst'
    builds = %w[0.3.2 0.4.0].zip([1522782297000, 1535422431000]).to_h do |number, time|
      ["aiofiles-#{number}-py35_0.tar.bz2", { name: 'aiofiles', version: number, sha256: 'a' * 64,
                                               timestamp: time, depends: number == '0.3.2' ? ['python >=3.5'] : [] }]
    end
    stub_request(:get, url).to_return(body: compressed({ packages: builds }.to_json))
    registry.sync_recently_updated_packages_async
    assert_equal ['aiofiles'], SyncCondaPackagesWorker.jobs.sole['args'][1]
    stub_request(:get, 'https://repo.anaconda.com/pkgs/main/linux-64/repodata.json.zst').to_return(status: 503)
    SyncCondaPackagesWorker.drain
    assert_equal "sha256-#{'a' * 64}", version.reload.integrity
    assert_equal 'preserved', version.metadata['other']
    assert_equal 'linux-32', version.metadata['arch']
    assert_equal '>=3.5', version.dependencies.sole.requirements
    assert_empty package.versions.find_by!(number: '0.4.0').dependencies
    assert_equal 2, package.versions.count
  ensure
    REDIS.del(key, "#{key}:channel") if key
    SyncCondaPackagesWorker.clear
  end

  test 'one broken shard does not block later packages and only failures are retried' do
    registry = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    key = registry.ecosystem_instance.index.snapshot_key
    stub_forge('example', nil)
    stub_request(:get, 'https://api.anaconda.org/package/conda-forge/example').to_return(body: '{}')
    bad = Digest::SHA256.digest('invalid')
    data = { 'info' => { 'subdir' => 'linux-64' }, 'shards' => { 'broken' => bad } }
    root = 'https://conda.anaconda.org/conda-forge/linux-64'
    stub_request(:get, "#{root}/repodata_shards.msgpack.zst").to_return(body: compressed(data.to_msgpack))
    stub_request(:get, "#{root}/#{bad.unpack1('H*')}.msgpack.zst").to_return(body: 'corrupt')
    registry.sync_recently_updated_packages_async
    digest = Digest::SHA256.hexdigest(REDIS.get(key))
    Rails.logger.expects(:warn).with(regexp_matches(%r{conda-forge\.org/broken.*Bad Conda shard})).twice
    SyncCondaPackagesWorker.new.perform(registry.id, %w[broken example], digest)
    assert_equal ['example'], registry.packages.pluck(:name)
    assert_equal [registry.id, ['broken'], digest], SyncCondaPackagesWorker.jobs.sole['args']
    assert_in_delta 1.minute.from_now.to_f, SyncCondaPackagesWorker.jobs.sole['at'], 2
    assert_raises(RuntimeError) { SyncCondaPackagesWorker.drain }
  ensure
    REDIS.del(key, "#{key}:channel") if key
    SyncCondaPackagesWorker.clear
  end

  test 'bulk conda-forge sync reads full indexes and preserves the build dependency constraints' do
    root = 'https://conda.anaconda.org/conda-forge'
    stub_request(:get, "#{root}/channeldata.json").to_return(body: '{"packages":{"other":{}}}')
    stub_request(:get, %r{\A#{Regexp.escape(root)}/[^/]+/repodata\.json\.zst\z})
      .to_return(body: compressed('{"packages":{}}'))
    record = { name: 'example', version: '2.0', build_number: 2, timestamp: 1742216960, depends: ['python >=3.12 *_cpython'] }
    builds = { 'example-2.0-2.conda' => record, 'example-2.0-1.conda' => record.merge(build_number: 1, timestamp: 1700000000000) }
    stub_request(:get, "#{root}/linux-64/repodata.json.zst")
      .to_return(body: compressed({ 'packages.conda' => builds,
                                   'packages' => { 'example-2.0-2.tar.bz2' => record },
                                   'signatures' => { 'example-2.0-2.conda' => { key: {} } } }.to_json))
    windows = record.merge(timestamp: 1750000000, depends: [])
    stub_request(:get, "#{root}/win-64/repodata.json.zst")
      .to_return(body: compressed({ 'packages.conda' => { 'example-2.0-win_2.conda' => windows } }.to_json))
    stub_request(:get, 'https://api.anaconda.org/package/conda-forge/example').to_return(body: '{}')
    registry = Registry.create!(@registry2.attributes.slice('name', 'url', 'ecosystem', 'metadata'))
    registry.sync_packages(['example'] + Array.new(499) { |i| "absent-#{i}" })
    version = registry.packages.find_by!(name: 'example').versions.sole
    assert_equal "#{root}/linux-64/example-2.0-2.conda", version.metadata['download_url']
    assert_equal Time.at(1700000000), version.published_at
    assert_equal '>=3.12 *_cpython', version.dependencies.sole.requirements
  end

  test 'package_metadata' do
    stub_main
    stub_request(:get, "https://api.anaconda.org/package/anaconda/aiofiles")
      .to_return({ status: 200, body: file_fixture('conda/aiofiles.json') })
    package_metadata = @ecosystem.package_metadata('aiofiles')

    assert_equal package_metadata[:name], "aiofiles"
    assert_nil package_metadata[:description], "aiofiles"
    assert_equal package_metadata[:homepage], "https://github.com/Tinche/aiofiles"
    assert_equal package_metadata[:licenses], "Apache 2.0"
    assert_equal package_metadata[:repository_url], "https://github.com/Tinche/aiofiles"
    assert_equal package_metadata[:downloads], 42567
    assert_equal package_metadata[:downloads_period], "total"
  end

  test 'downloads' do
    stub_request(:get, "https://api.anaconda.org/package/anaconda/aiofiles")
      .to_return({ status: 200, body: file_fixture('conda/aiofiles.json') })
    assert_equal @ecosystem.downloads('aiofiles'), 42567
  end

  test 'downloads returns nil on error' do
    stub_request(:get, "https://api.anaconda.org/package/anaconda/nonexistent")
      .to_return({ status: 404, body: '{"error": "not found"}' })
    assert_nil @ecosystem.downloads('nonexistent')
  end

  test 'conda-forge downloads' do
    stub_request(:get, "https://api.anaconda.org/package/conda-forge/aiofiles")
      .to_return({ status: 200, body: '{"ndownloads": 99999}' })
    assert_equal @ecosystem2.downloads('aiofiles'), 99999
  end

  test 'versions_metadata' do
    stub_main
    stub_request(:get, "https://api.anaconda.org/package/anaconda/aiofiles")
      .to_return({ status: 200, body: file_fixture('conda/aiofiles.json') })
    package_metadata = @ecosystem.package_metadata('aiofiles')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal %w[0.3.2 0.4.0], versions_metadata.pluck(:number)
    assert_equal ['2018-04-03 19:04:57 +0000', '2018-08-28 02:13:51 +0000'], versions_metadata.pluck(:published_at)
    versions_metadata.each do |version|
      assert_equal "sha256-#{'a' * 64}", version[:integrity]
      assert_equal 'Apache 2.0', version[:licenses]
      assert_equal 'linux-32', version[:metadata][:arch]
      assert_equal "https://repo.anaconda.com/pkgs/main/linux-32/aiofiles-#{version[:number]}-py35_0.tar.bz2",
                   version[:metadata][:download_url]
    end
  end

  test 'dependencies_metadata' do
    stub_main
    stub_request(:get, "https://api.anaconda.org/package/anaconda/aiofiles")
      .to_return({ status: 200, body: file_fixture('conda/aiofiles.json') })
    package_metadata = @ecosystem.package_metadata('aiofiles')
    dependencies_metadata = @ecosystem.dependencies_metadata('aiofiles', '0.4.0', package_metadata)
    
    assert_equal dependencies_metadata, [{:package_name=>"python", :requirements=>">=3.5,<3.6.0a0", :kind=>"runtime", :ecosystem=>"conda"}]
  end

  test 'conda-forge registry_url' do
    registry_url = @ecosystem2.registry_url(@package2)
    assert_equal registry_url, 'https://anaconda.org/conda-forge/aiofiles'
  end

  test 'conda-forge registry_url with version' do
    registry_url = @ecosystem2.registry_url(@package2, @version2)
    assert_equal registry_url, 'https://anaconda.org/conda-forge/aiofiles'
  end

  test 'conda-forge download_url' do
    download_url = @ecosystem2.download_url(@package2, @version2)
    assert_equal download_url, "https://anaconda.org/conda-forge/aiofiles/22.1.0/download/linux-64/aiofiles-22.1.0-py_0.tar.bz2"
  end

  test 'conda-forge documentation_url' do
    documentation_url = @ecosystem2.documentation_url(@package2)
    assert_nil documentation_url
  end

  test 'conda-forge documentation_url with version' do
    documentation_url = @ecosystem2.documentation_url(@package2, @version2.number)
    assert_nil documentation_url
  end

  test 'conda-forge install_command' do
    install_command = @ecosystem2.install_command(@package2)
    assert_equal install_command, 'conda install -c conda-forge aiofiles'
  end

  test 'conda-forge install_command with version' do
    install_command = @ecosystem2.install_command(@package2, @version2.number)
    assert_equal install_command, 'conda install -c conda-forge aiofiles=22.1.0'
  end

  test 'conda-forge check_status_url' do
    check_status_url = @ecosystem2.check_status_url(@package2)
    assert_equal check_status_url, "https://anaconda.org/conda-forge/aiofiles"
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_main
    stub_request(:get, "https://api.anaconda.org/package/anaconda/aiofiles")
      .to_return({ status: 200, body: file_fixture('conda/aiofiles.json') })

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('aiofiles')

    # check_status should reuse cached data
    status = @ecosystem.check_status(@package)
    assert_nil status

    # The anaconda.org HTML page should NOT have been hit
    assert_not_requested(:get, "https://anaconda.org/anaconda/aiofiles")
  end
end
