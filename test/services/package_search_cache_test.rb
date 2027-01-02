require "test_helper"

class PackageSearchCacheTest < ActiveSupport::TestCase
  test "overlapping searches reuse the result being computed" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    started = Queue.new
    release = Queue.new
    owner = Thread.new do
      PackageSearchCache.new("http", nil, {}).fetch(:facets) do
        started << true
        release.pop(timeout: 5)
        { total: 10 }
      end
    end
    assert started.pop(timeout: 2)
    follower = PackageSearchCache.new("http", nil, {})
    follower.define_singleton_method(:sleep) do |_duration|
      release << true
      owner.value
    end
    assert_equal({ total: 10 }, follower.fetch(:facets) { flunk "duplicate query" })
  ensure
    release << true
    owner&.join
  end
end
