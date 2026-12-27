require 'test_helper'

class DebSyncConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test 'a sync merges fresh upstream metadata while holding the package row lock' do
    name = "debian-#{SecureRandom.hex(6)}"
    registry = Registry.create!(name: name, url: "https://#{name}.example", ecosystem: 'debian', version: '13')
    package = registry.packages.create!(name: 'ruby-rack', ecosystem: 'debian', latest_release_number: '1.0-1',
      metadata: { upstream_repository_url: 'https://github.com/old/rack', upstream_repository_id: 123,
                  upstream_repository_source: 'homepage', upstream_repository_checked: '1.0-1' })
    stale = Package.find(package.id)
    registry.packages.stubs(:find_or_initialize_by).returns(stale)
    source = registry.ecosystem_instance
    source.stubs(:packaging_upstream_repository).returns(['https://github.com/rack/rack', 'debian/copyright'])
    source.update_upstream_repository(package)
    source.stubs(:fetch_package_metadata).returns({ name: package.name, homepage: 'https://github.com/old/rack',
                                                   version: '1.0-1', metadata: { component: 'main' } })

    other = Package.connection_pool.checkout
    locked = false
    source.define_singleton_method(:merge_existing_metadata) do |existing, incoming|
      begin
        other.execute("SELECT id FROM packages WHERE id = #{package.id} FOR UPDATE NOWAIT")
      rescue ActiveRecord::LockWaitTimeout
        locked = true
      end
      super(existing, incoming)
    end

    registry.sync_package(package.name, force: true)

    assert locked, 'a concurrent writer could lock the package during the merge'
    assert_equal 'https://github.com/rack/rack', package.reload.metadata['upstream_repository_url']
    assert_nil package.metadata['upstream_repository_id']
    assert_equal 'main', package.metadata['component']
  ensure
    Package.connection_pool.checkin(other) if other
    package&.destroy!
    registry&.destroy!
  end
end
