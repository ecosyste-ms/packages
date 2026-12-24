require "test_helper"

class HomebrewCaskTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: "homebrew-cask", url: "https://formulae.brew.sh/cask/",
                                 ecosystem: "homebrew", default: false, metadata: { "kind" => "cask" })
  end

  test "discovers enabled tokens and reads both cask feeds" do
    index = [{ token: "anybar", name: ["AnyBar"] }, { token: "old", disabled: true }]
    stub_request(:get, "https://formulae.brew.sh/api/cask.json").to_return(body: index.to_json)
    %w[new updated].each do |type|
      stub_request(:get, "https://formulae.brew.sh/feeds/cask-#{type}.xml").to_return(body: <<~XML)
        <rss version="2.0"><channel><item>
          <link>https://formulae.brew.sh/cask/#{type}@2</link>
          <pubDate>Tue, 01 Dec 2026 09:00:00 GMT</pubDate>
        </item></channel></rss>
      XML
    end

    assert_equal ["anybar"], @registry.missing_package_names
    assert_equal %w[new@2 updated@2], @registry.recently_updated_package_names.sort
  end

  test "a formula and a cask with the same name and version resolve independently" do
    formulae = Registry.create!(name: "formulae.brew.sh", url: "https://formulae.brew.sh", ecosystem: "homebrew", default: true)
    formula = formulae.packages.create!(name: "codex", ecosystem: "homebrew")
    version = formula.versions.create!(registry: formulae, number: "0.180.0")
    stub_cask(token: "codex", name: ["Codex"], version: version.number, homepage: "https://github.com/openai/codex",
              analytics: { install: { "30d" => { codex: 123 } } }, depends_on: { cask: ["docker"], formula: ["git"] })
    @registry.sync_package("codex")
    cask = @registry.packages.find_by!(name: "codex")
    release = cask.versions.sole

    assert_equal 123, cask.downloads
    assert_equal "https://github.com/openai/codex", cask.repository_url
    assert_equal "brew install --cask codex", release.install_command
    assert_equal ["docker"], release.dependencies.pluck(:package_name)
    assert_equal version, PurlVersionLookup.new(version.purl).call.version
    assert_equal release, PurlVersionLookup.new(release.purl).call.version
  end

  test "refreshes latest without treating the binary host as the source" do
    data = { token: "obsidian", name: ["Obsidian"], homepage: "https://obsidian.md", version: "latest",
             url: "https://github.com/obsidianmd/obsidian-releases/releases/download/v1/app.dmg", sha256: "a" * 64 }
    stub_cask(data)
    @registry.sync_package("obsidian")
    package = @registry.packages.find_by!(name: "obsidian")
    assert_nil package.repository_url
    assert_nil package.download_url
    assert_nil package.versions.sole.download_url
    assert_equal "sha256-#{'a' * 64}", package.versions.sole.integrity

    stub_cask(data.merge(url: "https://obsidian.md/app.dmg", sha256: "no_check", disabled: true))
    Registry.find(@registry.id).sync_package("obsidian", force: true)
    assert_equal "removed", package.reload.status
    version = package.versions.sole
    assert_nil version.integrity
  end

  test "re-enabling a cask restores only its current version" do
    data = { token: "example", name: ["Example"], url: "https://example.org/app.dmg" }
    ["1.0", "latest"].each do |number|
      stub_cask(data.merge(version: number))
      Registry.find(@registry.id).sync_package("example", force: true)
    end
    package = @registry.packages.find_by!(name: "example")
    stub_cask(data.merge(version: "latest", disabled: true))
    Registry.find(@registry.id).sync_package("example", force: true)
    assert_empty package.versions.active

    stub_cask(data.merge(version: "latest", disabled: false))
    CheckPackageStatusWorker.new.perform(@registry.id, package.id)
    assert_equal "latest", package.reload.latest_release_number
    assert_equal ["latest"], package.versions.active.pluck(:number)
    assert_equal package.versions.active.sole, PurlVersionLookup.new(package.purl).call.version
  end

  test "the current cask version takes precedence over older stable versions" do
    %w[1.9.5 2.0].each do |number|
      stub_cask(token: "example", name: ["Example"], version: number)
      Registry.find(@registry.id).sync_package("example", force: true)
    end
    package = @registry.packages.find_by!(name: "example")
    assert_equal "2.0", package.latest_release_number
    assert_equal "2.0", PurlVersionLookup.new(package.purl).call.version.number
    assert_equal 2, package.versions.active.count
  end

  test "refreshes cask dependencies in place when the version number stays the same" do
    data = { token: "example", name: ["Example"], version: "latest" }
    stub_cask(data.merge(depends_on: { cask: %w[docker inkscape] }))
    version = @registry.sync_package("example").versions.sole
    retained = version.dependencies.find_by!(package_name: "docker")

    stub_cask(data.merge(depends_on: { cask: %w[docker obs] }))
    Registry.find(@registry.id).sync_package("example", force: true)
    assert_equal %w[docker obs], version.dependencies.order(:package_name).pluck(:package_name)
    assert_equal retained.id, version.dependencies.find_by!(package_name: "docker").id

    stub_cask(data)
    Registry.find(@registry.id).sync_package("example", force: true)
    assert_empty version.dependencies.reload
  end

  test "status checks require current cask metadata before restoring a missing package" do
    stub_cask(token: "example", name: ["Example"], version: "latest")
    package = @registry.sync_package("example")
    stub_request(:get, "https://formulae.brew.sh/api/cask/example.json").to_return(status: 404)
    stub_request(:head, "https://formulae.brew.sh/cask/example").to_return({ status: 404 }, { status: 200 })

    2.times do
      CheckPackageStatusWorker.new.perform(@registry.id, package.id)
      assert_equal "removed", package.reload.status
      assert_nil package.latest_release_number
      assert_empty package.versions.active
    end
  end

  test "a failed disable sync keeps the package and version active" do
    data = { token: "example", name: ["Example"], version: "latest" }
    stub_cask(data)
    package = @registry.sync_package("example")
    stub_cask(data.merge(disabled: true))
    registry = Registry.find(@registry.id)
    registry.ecosystem_instance.stubs(:update_existing_versions).raises(RuntimeError)
    assert_raises(RuntimeError) { registry.sync_package("example", force: true) }
    assert_nil package.reload.status
    assert_nil package.versions.sole.status
  end

  def stub_cask(data)
    stub_request(:get, "https://formulae.brew.sh/api/cask/#{data[:token]}.json").to_return(body: data.to_json)
  end
end
