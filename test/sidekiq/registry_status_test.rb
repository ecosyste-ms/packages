require "test_helper"

class RegistryStatusTest < ActiveSupport::TestCase
  def create_package(ecosystem, host, name)
    registry = Registry.create!(name: host, url: "https://#{host}", ecosystem: ecosystem)
    registry.packages.create!(name: name, ecosystem: ecosystem, status: 'active', description: 'Original')
  end

  test 'registry failures during sync preserve active packages and their descriptions' do
    packages = [
      create_package('npm', 'registry.npmjs.org', 'debug'),
      create_package('puppet', 'forge.puppet.com', 'puppetlabs-stdlib'),
      create_package('cocoapods', 'pods.example.org', 'Alamofire'),
      create_package('conan', 'conan.io', 'zlib')
    ]
    stub_request(:get, %r{https://(registry\.npmjs\.org|forge\.puppet\.com|cdn\.cocoapods\.org|conan\.io)/})
      .to_return(status: 503, body: '{"error":"Service unavailable"}')

    packages.each do |package|
      SyncPackageByIdWorker.new.perform(package.registry_id, package.id)
      assert_equal 'active', package.reload[:status], package.name
      assert_equal 'Original', package.description
      assert_predicate package.last_status_checked_at, :present?
    end
  end

  test 'CocoaPods requires a usable index to confirm a missing pod' do
    package = create_package('cocoapods', 'pods.example.org', 'MissingPod')
    stub_request(:get, %r{https://cdn\.cocoapods\.org/all_pods_versions_}).to_return(body: "OtherPod/1.0.0\n")
    stub_request(:get, 'https://cdn.cocoapods.org/all_pods.txt').to_return(
      { status: 503, body: 'Service unavailable' },
      { body: "Alamofire\nCafé\n".b }
    )
    %w[active removed].each do |status|
      CheckPackageStatusWorker.new.perform(package.registry_id, package.id)
      assert_equal status, package.reload[:status]
    end
  end

  test 'a listed pod keeps its status when its version index is unavailable' do
    package = create_package('cocoapods', 'pods.example.org', 'Alamofire')
    stub_request(:get, %r{https://cdn\.cocoapods\.org/all_pods_versions_}).to_return(status: 503)
    stub_request(:get, 'https://cdn.cocoapods.org/all_pods.txt').to_return(body: "Alamofire\nOtherPod\n")
    stub_request(:head, 'https://pods.example.org/pods/Alamofire').to_return(status: 404)
    CheckPackageStatusWorker.new.perform(package.registry_id, package.id)
    assert_equal 'active', package.reload[:status]
    assert_not_requested :head, 'https://pods.example.org/pods/Alamofire'
  end

  test 'an empty Conan catalog cannot confirm removal' do
    package = create_package('conan', 'conan.io', 'zlib')
    stub_request(:get, 'https://conan.io/api/search/all?topics=&licenses=').to_return(body: '{}')
    CheckPackageStatusWorker.new.perform(package.registry_id, package.id)
    assert_equal 'active', package.reload[:status]
  end

  test 'npm distinguishes a failed check from an unpublished or missing package' do
    package = create_package('npm', 'registry.npmjs.org', 'debug')
    stub_request(:get, 'https://registry.npmjs.org/debug').to_return(
      { body: '{"name":"debug","time":{"unpublished":{"time":"2026-01-01"}}}' },
      { status: 503, body: '{"error":"Service unavailable"}' },
      { status: 404, body: '{"error":"Not found"}' }
    )
    %w[unpublished unpublished removed].each do |status|
      CheckPackageStatusWorker.new.perform(package.registry_id, package.id)
      assert_equal status, package.reload[:status]
    end
  end

  test 'Puppet distinguishes an unpublished module from a missing one' do
    package = create_package('puppet', 'forge.puppet.com', 'puppetlabs-stdlib')
    stub_request(:get, 'https://forge.puppet.com/v3/modules/puppetlabs-stdlib').to_return(
      { body: '{"slug":"puppetlabs-stdlib","current_release":null}' },
      { status: 404, body: '{"error":"Not found"}' }
    )
    %w[unpublished removed].each do |status|
      CheckPackageStatusWorker.new.perform(package.registry_id, package.id)
      assert_equal status, package.reload[:status]
    end
  end
end
