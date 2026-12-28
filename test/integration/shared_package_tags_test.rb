require "test_helper"

class SharedPackageTagsTest < ActionDispatch::IntegrationTest
  setup do
    @previous = ENV["SHARED_PACKAGE_TAGS"]
    ENV["SHARED_PACKAGE_TAGS"] = "true"
    @registry = Registry.create!(name: "crates.io", url: "https://crates.io", ecosystem: "cargo")
    @repo = Repository.create!(id: 501)
    @tags = [{"name" => "v1", "sha" => "first"}, {"name" => "1", "sha" => "second"}]
    @tags.each_with_index.to_a.reverse_each { |tag, i| @repo.tags.create!(position: i, metadata: tag) }
    @snapshot = {"id" => @repo.id, "fork" => false, "tags" => [{"name" => "old"}]}
    @package = @registry.packages.create!(name: "rand", ecosystem: "cargo", repo_metadata: @snapshot)
  end

  teardown do
    ENV["SHARED_PACKAGE_TAGS"] = @previous
  end

  test "full package reads preserve metadata, tag order and the stored snapshot" do
    path = api_v1_registry_package_path(@registry, @package)
    ENV["SHARED_PACKAGE_TAGS"] = "false"
    get path
    original = response.parsed_body
    assert_equal @snapshot, original.fetch("repo_metadata")

    ENV["SHARED_PACKAGE_TAGS"] = "true"
    get path, headers: {"If-None-Match" => response.headers.fetch("ETag")}
    assert_response :success
    assert_equal original.merge("repo_metadata" => @snapshot.merge("tags" => @tags)), response.parsed_body
    assert_equal @snapshot, @package.reload.repo_metadata
  end

  test "lists batch shared repositories, keep missing links and skip compact responses" do
    @registry.packages.create!(name: "rand-core", ecosystem: "cargo", repo_metadata: {"id" => 501})
    @registry.packages.create!(name: "missing", ecosystem: "cargo", repo_metadata: @snapshot.merge("id" => 502))
    @registry.packages.create!(name: "unlinked", ecosystem: "cargo", repo_metadata: nil)
    other = Repository.create!(id: 503)
    other.tags.create!(position: 0, metadata: {name: "other"})
    @registry.packages.create!(name: "other", ecosystem: "cargo", repo_metadata: {"id" => other.id})
    path = api_v1_registry_packages_path(@registry)
    assert_queries_match(/FROM "tags"/, count: 1) { get path }
    rows = response.parsed_body.index_by { |p| p.fetch("name") }
    assert_equal @tags, rows.dig("rand", "repo_metadata", "tags")
    assert_equal @tags, rows.dig("rand-core", "repo_metadata", "tags")
    assert_equal [{"name" => "other"}], rows.dig("other", "repo_metadata", "tags")
    assert_equal @snapshot["tags"], rows.dig("missing", "repo_metadata", "tags")
    assert_nil rows.fetch("unlinked").fetch("repo_metadata")
    assert_no_queries_match(/FROM "(tags|repositories)"/) { get path, params: {compact: true} }
    assert_equal %w[fork id], response.parsed_body.first.fetch("repo_metadata").keys.sort
  end

  test "a shared tag refresh invalidates the package list even when no tags remain" do
    path = lookup_api_v1_packages_path(name: @package.name)
    get path
    etag = response.headers.fetch("ETag")
    assert_no_queries_match(/FROM "tags"/) do
      get path, headers: {"If-None-Match" => etag}
    end
    assert_response :not_modified
    Repository.sync_snapshot({"id" => @repo.id}, [], Time.current)
    get path, headers: {"If-None-Match" => etag}
    assert_response :success
    assert_equal [], response.parsed_body.first.fetch("repo_metadata").fetch("tags")
  end

  test "bulk lookup preserves per-package tag overrides for identical large snapshots" do
    snapshot = @snapshot.merge("description" => "x" * 20.kilobytes)
    @package.update!(repo_metadata: snapshot)
    sibling = @registry.packages.create!(name: "rand_core", ecosystem: "cargo", repo_metadata: snapshot)
    sibling.update_column(:repository_id, nil)

    post bulk_lookup_api_v1_packages_path, params: {names: %w[rand rand_core]}
    assert_response :success
    rows = response.parsed_body.index_by { |p| p.fetch("name") }
    assert_equal snapshot.merge("tags" => @tags), rows.dig("rand", "repo_metadata")
    assert_equal snapshot, rows.dig("rand_core", "repo_metadata")
    assert_equal @registry.name, rows.dig("rand_core", "registry", "name")
  end

  test "bulk lookup keeps the original tags when a repository is unsynced or mismatched" do
    Repository.create!(id: 502)
    @registry.packages.create!(name: "unsynced", ecosystem: "cargo", repo_metadata: @snapshot.merge("id" => 502))
    stale = @registry.packages.create!(name: "stale", ecosystem: "cargo", repo_metadata: @snapshot.merge("id" => 503))
    stale.update_column(:repository_id, @repo.id)

    post bulk_lookup_api_v1_packages_path, params: {names: %w[rand unsynced stale]}
    assert_response :success
    rows = response.parsed_body.index_by { |p| p.fetch("name") }
    assert_equal @tags, rows.dig("rand", "repo_metadata", "tags")
    assert_equal @snapshot["tags"], rows.dig("unsynced", "repo_metadata", "tags")
    assert_equal @snapshot["tags"], rows.dig("stale", "repo_metadata", "tags")
  end

  test "nested dependency versions match the first shared tag in repository order" do
    version = @package.versions.create!(number: "1")
    version.dependencies.create!(ecosystem: "cargo", package_name: "serde", requirements: "*")
    get api_v1_dependencies_url(version_id: version.id)
    row = response.parsed_body.first
    assert_equal @tags.first, row.dig("version", "related_tag")
    assert_equal @tags, row.dig("package", "repo_metadata", "tags")
  end
end
