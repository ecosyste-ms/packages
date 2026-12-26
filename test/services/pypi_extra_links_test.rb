require 'test_helper'
require 'open3'

class PypiExtraLinksTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'PyPI')
    @target = @registry.packages.create!(name: 'uvicorn', ecosystem: 'pypi')
  end

  test 'registry sync links extras without changing API names or environment markers' do
    stub_request(:get, 'https://pypi.org/pypi/client/json')
      .to_return(body: { info: { name: 'client', license: 'MIT' }, releases: { '1.0' => [] } }.to_json)
    stub_request(:get, 'https://pypistats.org/api/packages/client/recent')
      .to_return(body: { data: { last_month: 100 } }.to_json)
    requirements = [
      'Uvicorn[standard, test]>=0.29; python_version >= "3.9"', 'uvicorn[standard]', 'other', 'Client[all]'
    ]
    stub_request(:get, 'https://pypi.org/pypi/client/1.0/json')
      .to_return(body: { info: { requires_dist: requirements } }.to_json)
    @registry.stubs(:sync_maintainers)
    client = @registry.sync_package('client', force: true)
    version = client.versions.find_by!(number: '1.0')
    assert_equal [@target.id, @target.id, nil, nil], version.dependencies.order(:id).pluck(:package_id)
    assert_empty client.dependent_packages
    assert_equal [client.id], @target.dependent_packages.pluck(:id)
    assert_equal @target.id, version.dependencies.find_by!(package_name: 'uvicorn[standard]').find_package_id

    get api_v1_dependencies_url(package_name: 'Uvicorn[standard,test]')
    assert_response :success
    row = response.parsed_body.sole
    assert_equal 'Uvicorn[standard,test]', row.fetch('package_name')
    assert_equal '>=0.29', row.fetch('requirements')
    assert_equal 'python_version >= "3.9"', row.fetch('kind')
    assert_equal true, row.fetch('optional')
  end

  test 'repairs skip self references without skipping the same extras on another package' do
    client = @registry.packages.create!(name: 'client', ecosystem: 'pypi')
    dependency, self_reference = [client, @target].map do |source|
      source.versions.create!(number: '1').dependencies.create!(ecosystem: 'pypi', package_name: 'Uvicorn[all]', requirements: '*')
    end
    assert_nil self_reference.find_package_id
    assert_equal({ matched: 0, updated: 0 }, PypiExtraLinks.backfill([self_reference.id], apply: true))
    Dependency.update_missing_package_ids(batch_size: 1)
    assert_nil self_reference.reload.package_id
    assert_equal @target.id, dependency.reload.package_id
  end

  test 'periodic repair retries extras when the distribution arrives after its client' do
    client = @registry.packages.create!(name: 'client', ecosystem: 'pypi')
    dep = client.versions.create!(number: '1').dependencies.create!(ecosystem: 'pypi', package_name: 'Foo.Bar[test]', requirements: '*')
    assert_nil dep.find_package_id
    assert_no_queries_match(/FOR UPDATE/) do
      assert_equal 0, PypiExtraLinks.backfill([dep.id], apply: true)[:updated]
    end

    target = @registry.packages.create!(name: 'foo_bar', ecosystem: 'pypi', metadata: { normalized_name: 'foo-bar' })
    ENV.stubs(:fetch).with('CLICKHOUSE_URL').returns('http://mirror.test')
    ENV.stubs(:fetch).with('PYPI_REPAIR_CLICKHOUSE_USER').returns('reader')
    ENV.stubs(:fetch).with('PYPI_REPAIR_CLICKHOUSE_PASSWORD').returns('secret')
    stub_request(:post, %r{http://mirror.test/}).with(body: /SELECT max\(id\)/).to_return(body: "260000003\n")
    stub_request(:post, %r{http://mirror.test/}).with(body: /id BETWEEN 1 AND 260000000 ORDER BY id/, basic_auth: ['reader', 'secret'])
      .to_return(body: "#{dep.id}\n")
    stub_request(:post, %r{http://mirror.test/}).with(body: /id BETWEEN 260000001 AND 260000003 ORDER BY id/)
      .to_return(body: "260000001\n260000003\n")
    ids = PypiExtraLinks.mirror_ids.to_a
    assert_equal [dep.id, 260000001, 260000003], ids
    assert_equal 1, PypiExtraLinks.backfill(ids, apply: true)[:updated]
    assert_equal target.id, dep.reload.package_id
    assert_equal 0, PypiExtraLinks.backfill(ids, apply: true)[:updated]
  end

  test 'the scheduled command skips an unconfigured mirror without a shell' do
    command = JSON.parse(Rails.root.join('app.json').read).fetch('cron')
                  .find { |job| job['command'].include?('bin/backfill-pypi-extras') }.fetch('command')
    output, status = Open3.capture2e({ 'PYPI_REPAIR_CLICKHOUSE_USER' => nil }, *command.split)
    assert status.success?, output
    assert_includes output, 'Skipping PyPI extras repair'
  end

  test 'repair rejects invalid mirror IDs before applying a partial batch' do
    PypiExtraLinks.stubs(:mirror_query).with('SELECT max(id) FROM peerdb.dependencies').returns(3)
    PypiExtraLinks.stubs(:mirror_query).with(regexp_matches(/BETWEEN 1 AND 3/)).yields(StringIO.new("1\ninvalid\n3\n"))
    assert_raises(ArgumentError) do
      PypiExtraLinks.mirror_ids.each_slice(500) { flunk 'unexpected batch' }
    end
  end

  test 'repair rechecks the declaration when locking a candidate' do
    version = @registry.packages.create!(name: 'client', ecosystem: 'pypi').versions.create!(number: '1')
    dep = version.dependencies.create!(ecosystem: 'pypi', package_name: 'uvicorn[standard]', requirements: '*')
    change = lambda do |*args|
      next unless args.last[:sql].match?(/SELECT .* FROM "packages"/)
      dep.update_column(:package_name, 'missing[test]')
    end
    ActiveSupport::Notifications.subscribed(change, 'sql.active_record') do
      assert_queries_match(/FOR UPDATE OF dependencies/, count: 1) do
        assert_equal 0, PypiExtraLinks.backfill([dep.id], apply: true)[:updated]
      end
    end
    assert_nil dep.reload.package_id
  end

  test 'backfill previews, rechecks and applies only unlinked extras in the owning registry' do
    other = Registry.create!(name: 'mirror', url: 'https://mirror.example', ecosystem: 'pypi')
    version = @registry.packages.create!(name: 'client', ecosystem: 'pypi').versions.create!(number: '1')
    mirror = other.packages.create!(name: 'client', ecosystem: 'pypi').versions.create!(number: '1')
    rows = [
      [version, 'PyPI', 'uvicorn[standard]'], [mirror, 'pypi', 'uvicorn[standard]'],
      [version, 'npm', 'uvicorn[standard]'], [version, 'pypi', 'uvicorn[broken'],
      [version, 'pypi', 'uvicorn[standard]==1'], [version, 'pypi', 'uvicorn'],
      [version, 'pypi', 'uvicorn[other]']
    ].map do |owner, ecosystem, name|
      owner.dependencies.create!(ecosystem: ecosystem, package_name: name, requirements: '*')
    end
    ids = rows.map(&:id)
    assert_equal({ matched: 2, updated: 0 }, PypiExtraLinks.backfill(ids))
    assert_empty Dependency.where(id: ids).with_package
    rows.last.update_column(:package_id, version.package_id)
    assert_equal({ matched: 1, updated: 1 }, PypiExtraLinks.backfill(ids, apply: true))
    assert_equal [@target.id, nil, nil, nil, nil, nil, version.package_id], rows.map { |row| row.reload.package_id }
    assert_equal 'uvicorn[standard]', rows.first.package_name
    assert_equal({ matched: 0, updated: 0 }, PypiExtraLinks.backfill(ids, apply: true))
  end

  test 'normalized matches must be unique unless the distribution spelling is exact' do
    target = @registry.packages.create!(ecosystem: 'pypi', name: 'Foo_Bar', metadata: { normalized_name: 'foo-bar' })
    version = @target.versions.create!(number: '1')
    dep = version.dependencies.create!(ecosystem: 'pypi', package_name: 'Foo.Bar[http2]', requirements: '*')
    assert_equal target.id, dep.find_package_id
    @registry.packages.create!(ecosystem: 'pypi', name: 'Foo-Bar', metadata: { normalized_name: 'foo-bar' })
    assert_nil dep.find_package_id
    dep.update!(package_name: 'Foo_Bar[http2]')
    assert_equal target.id, dep.find_package_id
  end
end
