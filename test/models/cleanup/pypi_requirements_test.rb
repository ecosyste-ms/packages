require 'test_helper'
require 'open3'

class PypiRequirementsTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create!(name: 'pypi.org', url: 'https://pypi.org', ecosystem: 'PyPI')
    @package = @registry.packages.create!(name: 'urllib3', ecosystem: 'pypi')
    @version = @package.versions.create!(number: '2.0.5')
    @target = @registry.packages.create!(name: 'Brotli', ecosystem: 'pypi', metadata: { normalized_name: 'brotli' })
    @marker = "platform_python_implementation == 'CPython' and extra == 'brotli'"
    @dep = legacy('brotli>=1.0.9', kind: 'platform_python_implementation==CPythonandbrotli')
    @url = 'https://pypi.org/pypi/urllib3/2.0.5/json'
  end

  def legacy(name, **attrs)
    @version.dependencies.create!({ ecosystem: 'pypi', package_name: name, requirements: '*', kind: 'runtime' }.merge(attrs))
  end

  def upstream(declarations)
    stub_request(:get, @url).to_return(body: { info: { name: 'urllib3', version: '2.0.5', requires_dist: declarations } }.to_json)
  end

  test 'normal sync splits unspaced constraints on a new release' do
    stub_request(:get, 'https://pypi.org/pypi/urllib3/json')
      .to_return(body: { info: { name: 'urllib3', license: 'MIT' }, releases: { '2.5.0' => [] } }.to_json)
    stub_request(:get, 'https://pypistats.org/api/packages/urllib3/recent')
      .to_return(body: { data: { last_month: 100 } }.to_json)
    stub_request(:get, 'https://pypi.org/pypi/urllib3/2.5.0/json')
      .to_return(body: { info: { requires_dist: ["brotli>=1.0.9; #{@marker}", 'moto[s3]>=4.1.4'] } }.to_json)
    @registry.stubs(:sync_maintainers)
    @registry.sync_package('urllib3', force: true)
    release = @package.versions.find_by!(number: '2.5.0')
    assert_equal [['brotli', '>=1.0.9', @marker], ['moto[s3]', '>=4.1.4', 'runtime']],
      release.dependencies.order(:id).pluck(:package_name, :requirements, :kind)
    assert_equal 'brotli>=1.0.9', @dep.reload.package_name
  end

  test 'restores an original marker and exact fields through the API without replacing the row' do
    upstream(["brotli>=1.0.9; #{@marker}"])
    assert_equal 1, Cleanup::PypiRequirements.run(@version.id)[:matched]
    assert_equal 'brotli>=1.0.9', @dep.reload.package_name
    assert_equal 1, Cleanup::PypiRequirements.run(@version.id, apply: true)[:updated]
    assert_equal @version.updated_at, @version.reload.updated_at
    assert_equal @target.id, @dep.reload.package_id
    get api_v1_dependencies_url(package_name: 'brotli', version_id: @version.id)
    assert_response :success
    assert_equal [@dep.id, 'brotli', '>=1.0.9', @marker, true],
      response.parsed_body.sole.values_at('id', 'package_name', 'requirements', 'kind', 'optional')
    assert_equal 'no_candidates', Cleanup::PypiRequirements.run(@version.id, apply: true)[:status]
  end

  test 'preserves extras and leaves conflicting, ambiguous or unmatched declarations alone' do
    moto = @registry.packages.create!(name: 'moto', ecosystem: 'pypi')
    extra = legacy('moto[s3]>=4.1.4')
    wrong = legacy('pytest>=6.0')
    linked = legacy('linked==1', package_id: moto.id)
    conflict = legacy('other>=3', requirements: '<4')
    foreign = legacy('tool==2', ecosystem: 'npm')
    upstream(["brotli>=1.0.9; #{@marker}", "brotli>=1.0.9; #{@marker.tr("'", '"')}",
              'moto[s3]>=4.1.4', 'pytest>=7.0', 'linked==1', 'other>=3', 'tool==2'])
    assert_equal 1, Cleanup::PypiRequirements.run(@version.id, apply: true)[:updated]
    assert_equal ['moto[s3]', '>=4.1.4', moto.id], extra.reload.values_at(:package_name, :requirements, :package_id)
    [@dep, wrong, linked, conflict, foreign].each do |dep|
      assert_equal dep.attributes, Dependency.find(dep.id).attributes
    end
  end

  test 'missing release leaves the dependency unchanged' do
    stub_request(:get, @url).to_return(status: 404, body: '{}')
    assert_equal 'unverified_release', Cleanup::PypiRequirements.run(@version.id, apply: true)[:status]
    assert_equal @dep.attributes, Dependency.find(@dep.id).attributes
  end

  test 'the command reports a failed input and processes the next version before exiting nonzero' do
    output, _, status = Open3.capture3(RbConfig.ruby, 'bin/repair-pypi-requirements', stdin_data: "bad-id\n-1\n")
    rows = output.lines.grep(/^\{/).map { |line| JSON.parse(line) }
    assert_equal 1, status.exitstatus
    assert_equal ['failed', 'outside_pypi'], rows.pluck('status')
    assert_equal [1, 'ArgumentError'], rows.first.values_at('line', 'error')
    assert_equal(-1, rows.last['version_id'])
  end

  test 'a link made during the source lookup survives the cleanup' do
    stub_request(:get, @url).to_return do
      @dep.update_column(:package_id, @target.id)
      { body: { info: { name: 'urllib3', version: '2.0.5', requires_dist: ["brotli>=1.0.9; #{@marker}"] } }.to_json }
    end
    assert_equal 0, Cleanup::PypiRequirements.run(@version.id, apply: true)[:updated]
    assert_equal ['brotli>=1.0.9', @target.id], @dep.reload.values_at(:package_name, :package_id)
  end
end
