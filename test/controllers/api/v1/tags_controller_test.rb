require "test_helper"

class ApiV1TagsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create!(name: "npmjs.org", url: "https://npmjs.org", ecosystem: "npm")
    @repo = Repository.create!(id: 501)
    @tags = [{"name" => "v1", "sha" => "first"}, {"name" => "1", "sha" => "second"}]
    @tags.each_with_index.to_a.reverse_each { |tag, i| @repo.tags.create!(position: i, metadata: tag) }
    @package = @registry.packages.create!(name: "@scope/example.js", ecosystem: "npm",
      repo_metadata: {"id" => @repo.id, "tags" => [{"name" => "old"}]})
  end

  test "the package link returns paginated Git tags in repository order" do
    get api_v1_registry_package_path(@registry, @package)
    assert_response :success
    url = response.parsed_body.fetch("tags_url")
    get url, params: {per_page: 1}
    assert_response :success
    assert_equal [@tags.first.merge("related_versions" => [])], response.parsed_body
    assert_includes response.headers.fetch("Link"), 'rel="next"'
    get url, params: {per_page: 1, page: 2}
    assert_equal [@tags.last.merge("related_versions" => [])], response.parsed_body

    Repository.sync_snapshot({"id" => @repo.id}, [], Time.current)
    get url
    assert_equal [], response.parsed_body
  end

  test "a package named tags within a scope still has its own package page" do
    @registry.packages.create!(name: "@scope/tags", ecosystem: "npm", repo_metadata: {"id" => @repo.id})
    get "/api/v1/registries/npmjs.org/packages/@scope/tags"
    assert_equal "@scope/tags", response.parsed_body.fetch("name")
    get "/api/v1/registries/npmjs.org/package_tags/@scope%2Ftags"
    assert_equal @tags.map { |tag| tag.merge("related_versions" => []) }, response.parsed_body
  end

  test "matches one leading v in one query and only links versions of the requested package" do
    sibling = @registry.packages.create!(name: "sibling", ecosystem: "npm", repo_metadata: {"id" => @repo.id})
    sibling.versions.create!(number: "2")
    @repo.tags.create!(position: 2, metadata: {name: "v2"})
    @repo.tags.create!(position: 3, metadata: {name: "vv1"})
    %w[1 v1 vv1].each { |number| @package.versions.create!(number: number) }

    assert_queries_match(/FROM "versions"/, count: 1) do
      get api_v1_registry_package_tags_path(@registry, @package)
    end
    matches = response.parsed_body.pluck("related_versions")
    assert_equal [%w[1 v1], %w[1 v1], [], %w[vv1]], matches.map { |rows| rows.pluck("number") }
    matches.first.each do |match|
      get match.fetch("version_url")
      assert_response :success
      assert_equal match.fetch("number"), response.parsed_body.fetch("number")
    end
  end

  test "an unlinked package has an empty list and a missing package returns 404" do
    pkg = @registry.packages.create!(name: "plain", ecosystem: "npm")
    get api_v1_registry_package_tags_path(@registry, pkg)
    assert_response :success
    assert_equal [], response.parsed_body
    get api_v1_registry_package_tags_path(@registry, "missing")
    assert_response :not_found
  end
end
