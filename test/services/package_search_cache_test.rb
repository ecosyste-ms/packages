require "test_helper"

class PackageSearchCacheTest < ActiveSupport::TestCase
  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
  end

  test "overlapping searches share a result even after 350 ms" do
    follower = overlapping_search { { total: 10 } }
    assert_equal({ total: 10 }, follower.fetch(:facets) { flunk "duplicate query" })
  end

  test "only a concurrency rejection makes a waiting request busy" do
    [ClickhouseReader::Busy, ClickhouseReader::Unavailable].each do |error|
      follower = overlapping_search { raise error }
      assert_instance_of error, assert_raises(error) { follower.fetch(:facets) { flunk "duplicate query" } }
    end
    assert_equal({ total: 5 }, PackageSearchCache.new("http", nil, {}).fetch(:facets) { { total: 5 } })
  end

  test "a stalled query gives waiting requests an outage after two seconds" do
    owner = PackageSearchCache.new("http", nil, {})
    follower = PackageSearchCache.new("http", nil, {})
    waited = 0
    follower.define_singleton_method(:sleep) { |duration| waited += duration }
    owner.fetch(:facets) do
      error = assert_raises(ClickhouseReader::Unavailable) { follower.fetch(:facets) { flunk "duplicate query" } }
      assert_instance_of ClickhouseReader::Unavailable, error
      assert_in_delta 2, waited
      { total: 10 }
    end
  end

  test "a cache write error falls back to an uncached search" do
    Rails.cache.stubs(:write).returns(nil)
    assert_equal({ total: 3 }, PackageSearchCache.new("http", nil, {}).fetch(:facets) { { total: 3 } })
  end

  def overlapping_search
    started = Queue.new
    release = Queue.new
    owner = Thread.new do
      PackageSearchCache.new("http", nil, {}).fetch(:facets) do
        started << true
        release.pop(timeout: 5)
        yield
      end
    rescue ClickhouseReader::Unavailable => error
      error
    end
    assert started.pop(timeout: 2)
    follower = PackageSearchCache.new("http", nil, {})
    waited = 0
    follower.define_singleton_method(:sleep) do |duration|
      waited += duration
      next if waited < 0.35

      release << true
      owner.value
    end
    follower
  end
end
