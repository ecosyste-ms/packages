require 'test_helper'

class PackageJsonHelperTest < ActionView::TestCase
  test 'identical snapshots share a decoded object only while rendering the list' do
    raw = { 'tags' => 500.times.map { |i| { 'name' => "v#{i}", 'sha' => i.to_s.rjust(40, '0') } } }.to_json
    first = Package.instantiate('repo_metadata' => raw)
    second = Package.instantiate('repo_metadata' => raw.dup)
    first.response_tags = []

    a, b = packages_for_rendering([first, second])

    assert_same a.repo_metadata, b.repo_metadata
    assert_empty a.response_repo_metadata.fetch('tags')
    assert_equal 500, b.response_repo_metadata.fetch('tags').size
    refute_same first.repo_metadata, second.repo_metadata
  end
end
