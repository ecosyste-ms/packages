require 'test_helper'

class RepositoryTest < ActiveSupport::TestCase
  test "version matches keep repository order and ignore malformed names" do
    repository = Repository.create!(id: 5_000_000_000)
    payload = { "name" => "v1.0", "sha" => "abc123", "release_url" => nil }
    repository.tags.create!(position: 3, metadata: { "name" => "1.0" })
    repository.tags.create!(position: 2, metadata: payload)
    repository.tags.create!(position: 1, metadata: { "name" => 1.0 })

    assert_equal payload, repository.tags.for_version("v1.0").first.metadata
    assert_equal [2, 3], repository.tags.for_version("1.0").pluck(:position)
  end

  test "version matching removes only one lowercase v" do
    repository = Repository.create!(id: 42)
    %w[vv2 V2 2].each_with_index do |name, position|
      repository.tags.create!(position: position, metadata: { "name" => name })
    end

    assert_equal %w[v2 V2 2], repository.tags.pluck(:version_number)
  end

  test "long tag names remain searchable without overflowing the index" do
    repository = Repository.create!(id: 42)
    name = SecureRandom.hex(3200)
    repository.tags.create!(position: 1, metadata: { "name" => name })

    assert_equal name, repository.tags.for_version(name).first.metadata["name"]
    assert_equal name, Tag.for_versions([[42, name]]).fetch([42, name])["name"]
  end

  test "repository ids must come from Repos" do
    assert_raises(ActiveRecord::NotNullViolation) { Repository.create! }
  end

  test "deleting a repository removes only its own tags" do
    first = Repository.create!(id: 42)
    second = Repository.create!(id: 43)
    [first, second].each { |repo| repo.tags.create!(position: 1, metadata: { "name" => "v1" }) }

    first.delete

    assert_empty first.tags.reload
    assert_equal 1, second.tags.count
  end
end
