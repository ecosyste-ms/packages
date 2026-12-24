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
    assert_equal "sha256-#{'a' * 64}", package.versions.sole.integrity

    stub_cask(data.merge(url: "https://obsidian.md/app.dmg", sha256: "no_check", disabled: true))
    Registry.find(@registry.id).sync_package("obsidian", force: true)
    assert_equal "removed", package.reload.status
    version = package.versions.sole
    assert_equal "https://obsidian.md/app.dmg", version.download_url
    assert_nil version.integrity
  end

  def stub_cask(data)
    stub_request(:get, "https://formulae.brew.sh/api/cask/#{data[:token]}.json").to_return(body: data.to_json)
  end
end
