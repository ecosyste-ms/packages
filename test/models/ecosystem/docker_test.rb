require "test_helper"

class DockerTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create(default: true, name: 'hub.docker.com', url: 'https://hub.docker.com', ecosystem: 'docker')
    @ecosystem = Ecosystem::Docker.new(@registry)
    @package = @registry.packages.create(ecosystem: 'docker', name: 'library/nginx')
    @version = @package.versions.create(number: '1.27.0')
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal 'pkg:docker/library/nginx', purl
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal 'pkg:docker/library/nginx@1.27.0', purl
    assert Purl.parse(purl)
  end

  test 'purl resolves back to the package' do
    assert_equal [@package], Package.purl(@ecosystem.purl(@package)).to_a
  end
end
