require "test_helper"

class JsrTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(default: true, name: "jsr.io", url: "https://jsr.io", ecosystem: "jsr")
    @ecosystem = Ecosystem::Jsr.new(@registry)
  end

  test "all_package_names includes the scope across pages" do
    stub_request(:get, "https://api.jsr.io/packages?limit=100&page=1")
      .to_return(body: { total: 2, items: [{ scope: "std", name: "assert" }] }.to_json)
    stub_request(:get, "https://api.jsr.io/packages?limit=100&page=2")
      .to_return(body: { total: 2, items: [{ scope: "other", name: "assert" }] }.to_json)

    assert_equal ["@std/assert", "@other/assert"], @ecosystem.all_package_names
  end

  test "all_package_names skips packages without versions" do
    stub_request(:get, "https://api.jsr.io/packages?limit=100&page=1").to_return(body: {
      total: 2, items: [{ scope: "std", name: "assert", versionCount: 62 }, { scope: "std2", name: "11", versionCount: 0 }]
    }.to_json)

    assert_equal ["@std/assert"], @ecosystem.all_package_names
  end

  test "recently_updated_package_names combines new packages and new releases" do
    stub_request(:get, "https://api.jsr.io/stats").to_return(body: {
      newest: [{ scope: "std", name: "assert" }],
      updated: [{ scope: "std", package: "assert" }, { scope: "std", package: "path" }]
    }.to_json)

    assert_equal ["@std/assert", "@std/path"], @ecosystem.recently_updated_package_names
  end

  def stub_assert_package
    url = "https://api.jsr.io/scopes/std/packages/assert"
    stub_request(:head, "https://jsr.io/@std/assert").to_return(status: 200)
    stub_request(:get, url).to_return(body: file_fixture("jsr/assert.json"))
    stub_request(:get, "https://jsr.io/@std/assert/meta.json").to_return(body: file_fixture("jsr/meta.json"))
    stub_request(:get, "https://npm.jsr.io/@jsr/std__assert").to_return(body: file_fixture("jsr/npm.json"))
    stub_request(:get, "#{url}/versions/0.225.0/dependencies").to_return(body: "[]")
    stub_request(:get, "#{url}/versions/1.0.14/dependencies").to_return(body: [
      { kind: "jsr", name: "@std/internal", constraint: "^1.0.10", path: "diff" },
      { kind: "jsr", name: "@std/internal", constraint: "^1.0.10", path: "format" }
    ].to_json)
  end

  test "sync_package imports releases, npm tarballs and dependencies across import paths" do
    stub_assert_package
    package = @registry.sync_package("@std/assert")

    assert_equal "std", package.namespace
    assert_equal "pkg:jsr/%40std/assert", package.purl
    assert_equal "https://jsr.io/@std/assert", package.registry_url
    assert_equal "https://github.com/denoland/std", package.repository_url
    assert_equal "1.0.14", package.metadata.dig("dist-tags", "latest")
    assert_equal "1.0.14", package.latest_version.number
    version = package.versions.find_by!(number: "1.0.14")
    assert_equal "https://jsr.io/@std/assert@1.0.14", version.registry_url
    assert_equal "https://npm.jsr.io/~/11/@jsr/std__assert/1.0.14.tgz", version.download_url
    assert_equal "2025-08-13", version.published_at.to_date.to_s
    assert_match(/\Asha512-/, version.integrity)
    assert_equal [["jsr", "@std/internal", "^1.0.10"]], version.dependencies.pluck(:ecosystem, :package_name, :requirements)
    yanked = package.versions.find_by!(number: "0.225.0")
    assert_equal "yanked", yanked.status
    assert_nil yanked.download_url
  end

  test "sync_package restores a previously yanked release" do
    stub_assert_package
    package = @registry.packages.create!(name: "@std/assert", ecosystem: "jsr")
    version = package.versions.create!(number: "1.0.14", status: "yanked")

    @registry.sync_package(package.name, force: true)

    assert_nil version.reload.status
    assert_equal "https://npm.jsr.io/~/11/@jsr/std__assert/1.0.14.tgz", version.download_url
    assert_match(/\Asha512-/, version.integrity)
  end

  test "package_metadata rejects missing packages" do
    stub_request(:get, "https://api.jsr.io/scopes/std/packages/missing").to_return(status: 404)

    assert_equal false, @ecosystem.package_metadata("@std/missing")
  end

  test "package_metadata rejects packages without versions" do
    stub_request(:get, "https://api.jsr.io/scopes/std2/packages/11")
      .to_return(body: { scope: "std2", name: "11", versionCount: 0 }.to_json)

    assert_equal false, @ecosystem.package_metadata("@std2/11")
  end
end
