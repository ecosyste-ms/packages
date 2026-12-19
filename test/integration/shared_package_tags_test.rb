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

  test "full responses omit only embedded tags regardless of the shared read setting" do
    @snapshot.merge!("tags_count" => 2, "tags_url" => "https://example.org/repo/tags")
    @package.update!(repo_metadata: @snapshot)
    %w[false true].each do |flag|
      ENV["SHARED_PACKAGE_TAGS"] = flag
      assert_no_queries_match(/FROM "(tags|repositories)"/) do
        get api_v1_registry_package_path(@registry, @package)
      end
      assert_response :success
      assert_equal @snapshot.except("tags"), response.parsed_body.fetch("repo_metadata")
      get response.parsed_body.fetch("tags_url")
      assert_equal @tags.map { |tag| tag.merge("related_versions" => []) }, response.parsed_body
    end
    assert_equal @snapshot, @package.reload.repo_metadata
  end

  test "lists and bulk lookups omit tags without loading the shared rows" do
    @registry.packages.create!(name: "unlinked", ecosystem: "cargo", repo_metadata: nil)
    assert_no_queries_match(/FROM "(tags|repositories)"/) do
      get api_v1_registry_packages_path(@registry)
      rows = response.parsed_body.index_by { |p| p.fetch("name") }
      assert_equal @snapshot.except("tags"), rows.dig("rand", "repo_metadata")
      assert_nil rows.fetch("unlinked").fetch("repo_metadata")

      post bulk_lookup_api_v1_packages_path, params: {names: %w[rand]}
      assert_equal @snapshot.except("tags"), response.parsed_body.sole.fetch("repo_metadata")
    end
  end

  test "nested dependency versions still use shared tags and invalidate cached responses on refresh" do
    version = @package.versions.create!(number: "1")
    version.dependencies.create!(ecosystem: "cargo", package_name: "serde", requirements: "*")
    path = api_v1_dependencies_url(version_id: version.id)
    get path
    row = response.parsed_body.sole
    assert_equal @tags.first, row.dig("version", "related_tag")
    assert_equal @snapshot.except("tags"), row.dig("package", "repo_metadata")
    etag = response.headers.fetch("ETag")
    Repository.sync_tags({"id" => @repo.id}, [], Time.current)
    get path, headers: {"If-None-Match" => etag}
    assert_response :success
    assert_nil response.parsed_body.sole.fetch("version").fetch("related_tag")
  end
end
