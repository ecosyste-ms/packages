require "test_helper"

class LuarocksTest < ActiveSupport::TestCase
  setup do
    @root = "https://luarocks.org"
    @registry = Registry.create!(default: true, name: "luarocks.org", url: @root, ecosystem: "luarocks")
    @ecosystem = @registry.ecosystem_instance
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
    SyncPackageWorker.clear
  end

  teardown { REDIS.del(@ecosystem.pending_names_key, @ecosystem.pending_versions_key) }

  def manifest(*versions)
    entries = versions.index_with { [{ arch: "rockspec" }] }
    stub_request(:get, "#{@root}/manifest.json").to_return(body: { repository: { "demo" => entries } }.to_json)
  end

  def rockspec(number, content)
    stub_request(:get, "#{@root}/demo-#{number}.rockspec").to_return(body: <<~LUA)
      package = "Demo"
      version = "#{number}"
      source = { url = "git+https://github.com/example/demo.git" }
      #{content}
    LUA
  end

  test "imports the default root and declared rockspec metadata without inferring dates or downloads" do
    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    %w[luasocket-3.1.0-1 rocks.nvim-2.27.0-1].each do |rock|
      stub_request(:get, "#{@root}/#{rock}.rockspec").to_return(body: file_fixture("luarocks/#{rock}.rockspec").read)
    end

    assert_equal %w[luasocket rocks.nvim], @registry.all_package_names.sort
    package = @registry.sync_package("luasocket")
    assert_equal "Network support for the Lua language", package.description
    assert_equal "MIT", package.licenses
    assert_equal "https://github.com/lunarmodules/luasocket", package.repository_url
    assert_equal package.repository_url, package.homepage
    assert_nil package.downloads
    assert_equal "#{@root}/search?q=luasocket", package.registry_url
    assert_equal "luarocks install luasocket", package.install_command
    version = package.versions.sole
    assert_equal "#{@root}/luasocket-3.1.0-1.rockspec", version.registry_url
    assert_equal "#{@root}/luasocket-3.1.0-1.src.rock", version.download_url
    assert_equal "pkg:luarocks/luasocket@3.1.0-1", version.purl
    assert_equal "MIT", version.licenses
    assert_nil version.registry_published_at
    assert_equal "v3.1.0", version.metadata.dig("source", "tag")
    assert_equal ["lua >= 5.1"], version.metadata["dependencies"]
    assert_empty version.dependencies

    plugin = @registry.sync_package("rocks.nvim")
    assert_equal ["neovim"], plugin.keywords_array
    release = plugin.versions.sole
    assert_nil release.download_url
    assert_equal "https://github.com/nvim-neorocks/rocks.nvim/archive/v2.27.0.zip", release.metadata.dig("source", "url")
    assert_equal %w[fidget.nvim fzy nvim-nio rtp.nvim toml-edit], release.dependencies.pluck(:package_name).sort
    assert_equal ">= 1.1.0", release.dependencies.find_by!(package_name: "fidget.nvim").requirements
  end

  test "uses numeric version components, prerelease suffixes and rockspec revisions" do
    numbers = %w[1.0-1 2.1.0.9-1 2.1.0.10-1 2.1.0.10-10 2.1.0.10-2 2.1.0.10rc1-1 2.1.0.10alpha2-1 3.0rc1-1 cvs-1 scm-1 dev-1]
    manifest(*numbers)
    numbers.each { |number| rockspec(number, "description = { summary = '#{number}' }") }
    package = @registry.sync_package("demo")

    assert_equal "2.1.0.10-10", package.description
    assert_equal package.description, package.latest_release_number
    assert_equal package.description, package.latest_version_from(package.versions.reverse).number
    assert_equal %w[dev-1 scm-1 cvs-1 3.0rc1-1 2.1.0.10-10 2.1.0.10-2 2.1.0.10-1 2.1.0.10rc1-1 2.1.0.10alpha2-1 2.1.0.9-1 1.0-1], package.versions.sort.map(&:number)
    assert package.latest_version.stable?
    assert package.versions.find_by!(number: "2.1.0.10rc1-1").prerelease?
    assert_operator Ecosystem::Luarocks.compare_versions("1.0rc-1", "1.0-1"), :<, 0
    assert_operator Ecosystem::Luarocks.compare_versions("1.0rc1.2-1", "1.0rc1-1"), :>, 0
    assert_operator Ecosystem::Luarocks.compare_versions("1.0.0-1", "1.0-1"), :>, 0
  end

  test "falls back to a development version when nothing else is published" do
    manifest("scm-1", "dev-1")
    %w[scm-1 dev-1].each { |number| rockspec(number, "description = { summary = '#{number}' }") }
    package = @registry.sync_package("demo")

    assert_equal "dev-1", package.description
    assert_equal "dev-1", package.latest_release_number
  end

  test "keeps root spelling and does not promote placeholders over a published version" do
    manifest("@version@-1", "0.1-3")
    rockspec("@version@-1", "version = '@VERSION@-1'")
    rockspec("0.1-3", "description = { summary = 'actual release' }")
    package = @registry.sync_package("demo")
    assert_equal "actual release", package.description
    assert_equal %w[0.1-3 @version@-1], package.versions.sort.map(&:number)
    assert_equal "0.1-3", package.latest_release_number
    assert package.latest_version.stable?
  end

  test "reads unconditional declarations outside comments, strings, build tables and functions" do
    manifest("1-1")
    rockspec("1-1", <<~'LUA'.gsub("\n", "\r\n"))
      --[=[ dependencies = { "wrong" } ]=]
      local unused = determine_build_type()
      local major, revision = '1', "-1"
      local alias = major
      description = {
        ["summary"] = "Quoted \"}\" " .. alias .. revision;
        detailed --[[a field comment]] = [=[
      dependencies = {'hidden'}
      second line]=],
        issues_url = 'https://example.org/issues',
        maintainer = 'skip this field'
      }
      rockspec_format = '3.0'
      supported_platforms = { 'unix', '!windows' }
      source = {
        url = 'https://example.org', tag = 'v1', branch = 'stable', dir = 'demo', file = 'demo.zip',
        md5 = 'd41d8cd98f00b204e9800998ecf8427e', platforms = { unix = { dir = 'src' } }, unused = 'ignored'
      }
      dependencies = {
        'Vendor/Thing.lua>=2, <3'; 'Vendor/Thing.lua>=2, <3',
        platforms = { windows = {'win-only'} }
      }
      external_dependencies = { FOO = { header = "foo.h" } }
      test_dependencies = { 'te\115\z   t\x73' }
      -- test_dependencies = { 'wrong' }
      build_dependencies = { 'compiler~=2' }
      options.dependencies = { "inside-property" }
      local function build_for_platform()
        dependencies = { "inside" }
      end
      do
        if platform then dependencies = { "conditional" } end
      end
      local version = detect_build_version()
      build = { dependencies = { "build-table" }, modules = build_for_platform() }
    LUA

    package = @registry.sync_package("demo")
    assert_equal 'Quoted "}" 1-1', package.description
    version = package.versions.sole
    assert_equal "dependencies = {'hidden'}\nsecond line", version.metadata.dig("description", "detailed")
    refute version.metadata["description"].key?("maintainer")
    assert_equal "https://example.org/issues", version.metadata.dig("description", "issues_url")
    assert_equal "3.0", version.metadata["rockspec_format"]
    assert_equal %w[unix !windows], version.metadata["supported_platforms"]
    assert_equal({
      "url" => "https://example.org", "tag" => "v1", "branch" => "stable", "dir" => "demo", "file" => "demo.zip",
      "md5" => "d41d8cd98f00b204e9800998ecf8427e", "platforms" => { "unix" => { "dir" => "src" } }
    }, version.metadata["source"])
    assert_equal ["win-only"], version.metadata.dig("dependencies", "platforms", "windows")
    assert_equal "foo.h", version.metadata.dig("external_dependencies", "FOO", "header")
    assert_equal [["build", "compiler", "~=2"], ["runtime", "vendor/thing.lua", ">=2, <3"], ["test", "tests", "*"]],
                 version.dependencies.order(:kind).pluck(:kind, :package_name, :requirements)
  end

  test "reads empty descriptions and subsequent literal assignments using known strings" do
    manifest("1-1")
    rockspec("1-1", "description = {} external_dependencies = {} dependencies = {}")
    package = @registry.sync_package("demo")
    assert package
    metadata = package.versions.sole.metadata
    assert_equal({}, metadata["description"])
    assert_equal({}, metadata["external_dependencies"])
    assert_equal [], metadata["dependencies"]

    rockspec("1-1", <<~LUA)
      local title = package
      host = 'https://example.org/'
      description = {}
      description.detailed = title .. ' ' .. version
      source = {}
      source['url'] = host .. package .. '.zip'
      description.homepage = 'https://github.com/example/demo'
    LUA
    package = @registry.sync_package("demo", force: true)
    assert_equal "Demo 1-1", package.description
    assert_equal "https://example.org/Demo.zip", package.versions.sole.metadata.dig("source", "url")
    assert_equal "https://github.com/example/demo", package.repository_url

    rockspec("1-1", <<~LUA)
      description = { summary = 'start' }
      description.summary = package .. ' corrected'
      description.homepage = 'https://github.com/example/site'
      source.url = 'git+http://github.com/example/demo.git'
      if platform then description.summary = 'conditional' end
    LUA
    package = @registry.sync_package("demo", force: true)
    assert_equal "Demo corrected", package.description
    assert_equal "https://github.com/example/demo", package.repository_url
  end

  test "treats a field assigned nil as unset" do
    manifest("1-1")
    rockspec("1-1", <<~LUA)
      source = { url = 'https://example.org/demo.zip', tag = nil }
      description = { summary = 'Demo', license = 'MIT', labels = { 'demo', nil }, nil }
      description.license = nil
      dependencies = nil
      external_dependencies = nil
    LUA
    metadata = @registry.sync_package("demo").versions.sole.metadata
    assert_equal({ "url" => "https://example.org/demo.zip" }, metadata["source"])
    assert_equal({ "summary" => "Demo", "labels" => ["demo"] }, metadata["description"])
    refute metadata.key?("external_dependencies")
  end

  test "keeps a table with a quoted number key as a map" do
    fields = Ecosystem::Luarocks::Rockspec.new("external_dependencies = { ['1'] = { header = 'foo.h' } }").parse
    assert_equal({ "1" => { "header" => "foo.h" } }, fields["external_dependencies"])
  end

  test "named entries in a dependency table are not dependencies" do
    manifest("1-1")
    rockspec("1-1", <<~LUA)
      dependencies = { lua = 'lua >= 5.1' }
      build_dependencies = { 'compiler', lua = 'lua >= 5.1', platforms = { unix = { 'posix' } } }
      test_dependencies = { busted = 'busted' }
    LUA
    version = @registry.sync_package("demo").versions.sole
    assert_equal({ "lua" => "lua >= 5.1" }, version.metadata["dependencies"])
    assert_equal [%w[build compiler]], version.dependencies.pluck(:kind, :package_name)
  end

  test "reads fields that later statements add to or remove from a list" do
    manifest("1-1")
    rockspec("1-1", <<~LUA)
      dependencies = { 'lua >= 5.1', 'tree' }
      dependencies.platforms = { unix = { 'alnbox' } }
      build_dependencies = { 'compiler', platforms = { unix = {} } }
      build_dependencies.platforms = nil
    LUA
    version = @registry.sync_package("demo").versions.sole
    assert_equal({ "1" => "lua >= 5.1", "2" => "tree", "platforms" => { "unix" => ["alnbox"] } }, version.metadata["dependencies"])
    assert_equal ["compiler"], version.metadata["build_dependencies"]
    assert_equal %w[compiler tree], version.dependencies.pluck(:package_name).sort
  end

  test "bounds declaration reads and string expansion" do
    invalid = [
      " " * (1.megabyte + 1), "package = 'a\0b'", "package = '\\000'", "package = '\\255'",
      "source = [=[unclosed", "package = 'unclosed", "build = { ", "dependencies = { 'a' 'b' }",
      "dependencies =" + "{" * 34 + "}" * 34, "local x = 'a';" + "x = x .. x;" * 24 + "package = x",
      "description = {} description.'summary' = 'a'"
    ]
    invalid.each { |input| assert_nil Ecosystem::Luarocks::Rockspec.new(input).parse }
  end

  test "a failed or incomplete rockspec leaves the previous release intact until a successful correction" do
    manifest("1-1")
    rockspec("1-1", "dependencies = { 'one', 'two' }")
    package = @registry.sync_package("demo")
    version = package.versions.sole
    first = version.dependencies.find_by!(package_name: "one")
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(
      status: 206, body: "package='demo' version='1-1' source={url='https://example.org'}"
    )
    @registry.sync_package("demo", force: true)
    assert_equal 2, version.dependencies.count

    [
      "dependencies = { 'three', dynamic() }", "dependencies = {", "package = 'other'", "version = '2-1'",
      "dependencies = { 'three' } or choose()", "dependencies = { 'three', {} }", "dependencies = 'three'",
      "dependencies = { 'three', '\\999' }", "source = { }", "description = 'invalid'",
      "dependencies = {} dependencies[1] = 'replacement'", "dependencies = {} dependencies[#dependencies + 1] = 'extra'",
      "description = {} description.summary = compute()", "source.url = dynamic()",
      "source['url'] = fetch()", "source.platforms.linux = {}", "dependencies[1] = 'new'",
      "source.url = 'partial' or choose()",
      "description = { labels = { 1 } }", "description = { labels = { {} } }",
      "local package = lookup() description = { summary = package }",
      "host = 'old' host = lookup() source = { url = host }", "local host = 'old' host = lookup() source = { url = host }",
      "description = { license = {} }", "description = { labels = 'invalid' }",
      "source = nil", "description.summary = 'no table'"
    ].each do |text|
      rockspec("1-1", text)
      @registry.sync_package("demo", force: true)
      assert_equal %w[one two], version.dependencies.pluck(:package_name).sort, text
    end
    rockspec("1-1", "dependencies = { 'one', 'three' } description = { summary = 'corrected' }")
    package.update_versions
    assert_equal "corrected", package.reload.description
    assert package.versions_updated_at
    assert_equal first.id, version.dependencies.find_by!(package_name: "one").id
    assert_equal %w[one three], version.dependencies.pluck(:package_name).sort
    version.update!(status: "deprecated")
    rockspec("1-1", "dependencies = {}")
    assert_queries_match(/\ADELETE FROM "dependencies"/, count: 1) { 2.times { @registry.sync_package("demo", force: true) } }
    assert_empty version.dependencies.reload
    assert_equal "deprecated", version.reload.status
  end

  test "a bounded import rotates past failures and preserves the rest of the manifest on refresh" do
    manifest("1-1", "2-1", "3-1", "4-1")
    rockspec("4-1", "")
    stub_request(:get, "#{@root}/demo-3-1.rockspec").to_timeout
    rockspec("2-1", "")
    rockspec("1-1", "")

    stub_const(Ecosystem::Luarocks, :ROCKSPECS_PER_SYNC, 2) do
      @registry.sync_recently_updated_packages_async
      package = @registry.sync_package("demo")
      assert_equal ["4-1"], package.versions.pluck(:number)
      @cache.clear
      worker = Registry.find(@registry.id)
      worker.sync_package("demo", force: true)
      assert_equal %w[1-1 2-1 4-1], package.versions.active.pluck(:number).sort
      rockspec("3-1", "")
      worker.sync_package("demo", force: true)
      assert_equal 4, package.versions.active.count
      assert_requested :get, "#{@root}/demo-4-1.rockspec", times: 1

      worker.sync_package("demo", force: true)
      assert_equal 4, package.versions.active.count
      assert_requested :get, "#{@root}/demo-4-1.rockspec", times: 2
      worker.sync_package("demo", force: true)
      assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 2
    end
  end

  test "a persistently unavailable release does not starve corrections to other releases" do
    manifest("1-1", "2-1")
    rockspec("1-1", "dependencies = {'old'}")
    stub_request(:get, "#{@root}/demo-2-1.rockspec").to_return(status: 503)
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    @registry.sync_package("demo", force: true)
    rockspec("1-1", "dependencies = {'corrected'}")
    2.times { poll }
    assert_equal "corrected", package.versions.sole.dependencies.sole.package_name
  end

  test "stops reading a rockspec after repeated failures while other releases still refresh" do
    unreadable = { "2-1" => 'source.tag = "v" .. version:match("^(.-)-")', "3-1" => 'local number = version:gsub("^(.*)-.-$", "%1")' }
    manifest("1-1", *unreadable.keys)
    rockspec("1-1", "")
    unreadable.each { |number, text| rockspec(number, text) }
    6.times { poll }

    unreadable.each_key { |number| assert_requested :get, "#{@root}/demo-#{number}.rockspec", times: 3 }
    assert_equal ["1-1"], @registry.packages.sole.versions.active.pluck(:number)
    rockspec("1-1", "description = { summary = 'refreshed' }")
    2.times { poll }
    assert_equal "refreshed", @registry.packages.sole.description

    stub_request(:get, "#{@root}/manifest.json").to_return(body: {
      repository: { demo: { "1-1" => [{ arch: "rockspec" }, { arch: "src" }] } }
    }.to_json)
    rockspec("1-1", "source.url = version:lower()")
    WebMock.reset_executed_requests!
    6.times { poll }
    assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 3
  end

  test "stops queueing a package without a readable rockspec until its manifest entry changes" do
    manifest("1-1")
    rockspec("1-1", "source.url = version:lower()")
    assert_equal [["demo"], ["demo"], ["demo"], [], []], Array.new(5) { poll }
    @registry.sync_package("demo")
    assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 3

    stub_request(:get, "#{@root}/manifest.json").to_return(body: {
      repository: { demo: { "1-1" => [{ arch: "rockspec" }, { arch: "src" }] } }
    }.to_json)
    assert_equal [["demo"], ["demo"], ["demo"], []], Array.new(4) { poll }
    assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 6
  end

  test "unavailable rockspecs are retried for a day and missing ones three times" do
    manifest("1-1", "2-1", "3-1", "4-1", "5-1", "6-1")
    %w[1-1 6-1].each { |number| stub_request(:get, "#{@root}/demo-#{number}.rockspec").to_return(status: 503) }
    stub_request(:get, "#{@root}/demo-2-1.rockspec").to_timeout
    stub_request(:get, "#{@root}/demo-3-1.rockspec").to_return(status: 404)
    stub_request(:get, "#{@root}/demo-4-1.rockspec").to_return(status: 410)
    stub_request(:get, "#{@root}/demo-5-1.rockspec").to_return(status: 403)
    freeze_time do
      poll
      99.times { @registry.sync_package("demo", force: true) }
      travel 23.hours
      poll
      %w[1-1 2-1].each { |number| rockspec(number, "") }
      rockspec("6-1", "source.url = version:lower()")
      4.times { poll }
      assert_equal %w[1-1 2-1], @registry.packages.sole.versions.active.pluck(:number).sort
      travel 1.hour
      2.times { poll }
    end
    { "3-1" => 3, "4-1" => 3, "5-1" => 105, "6-1" => 104 }.each do |number, times|
      assert_requested :get, "#{@root}/demo-#{number}.rockspec", times: times
    end
  end

  test "an unavailable rockspec gets 96 attempts even when the first is a day old" do
    manifest("1-1")
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 503)
    freeze_time do
      poll
      94.times { @registry.sync_package("demo", force: true) }
      travel 1.day
      3.times { poll }
    end
    assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 96
  end

  test "a failing release does not repeat the reads of saved ones before their refresh" do
    release = [{ arch: "rockspec" }]
    others = ("a1".."a6").index_with { { "1-1" => release } }
    others.each_key { |name| @registry.packages.create!(name: name, ecosystem: "luarocks") }
    manifest("1-1")
    rockspec("1-1", "")
    @registry.sync_package("demo")
    stub_request(:get, "#{@root}/manifest.json").to_return(
      body: { repository: others.merge(demo: { "1-1" => release, "2-1" => release }) }.to_json
    )
    stub_request(:get, "#{@root}/demo-2-1.rockspec").to_return(status: 500)
    [1, 1, 2].each do |times|
      @registry.sync_recently_updated_packages_async
      Registry.find(@registry.id).sync_package("demo", force: true)
      assert_requested :get, "#{@root}/demo-1-1.rockspec", times: times
    end
  end

  test "a rockspec that cannot be saved does not block the other releases" do
    long = SecureRandom.alphanumeric(6_000)
    {
      "dependency" => "build_dependencies = { '#{long}' }",
      "label" => "description = { labels = { '#{long}' } }",
      "wide label" => "description = { labels = { '#{"\u20AC" * 400}' } }",
      "source" => "source.url = 'https://github.com/#{long}/demo'",
      "homepage" => "source.url = 'https://example.org/demo.zip' description = { homepage = 'https://github.com/#{long}/demo' }",
      "key" => "source.platforms = { \xFF = 'linux' }"
    }.each_with_index do |(field, text), i|
      number = "#{i + 2}-1"
      manifest("1-1", number)
      rockspec("1-1", "")
      rockspec(number, text)
      5.times { poll }
      assert_requested :get, "#{@root}/demo-#{number}.rockspec", times: 3
      assert_equal ["1-1"], @registry.packages.sole.versions.active.pluck(:number), field
    end
  end

  test "a rockspec with more than a thousand dependency entries counts as unreadable" do
    manifest("1-1", "2-1")
    dependencies = "dependencies = { 'lua', 'a1', #{(1..498).map { |i| "'a#{i}'" }.join(",")} } build_dependencies = { #{(1..500).map { |i| "'b#{i}'" }.join(",")} }"
    rockspec("1-1", dependencies)
    rockspec("2-1", "#{dependencies} test_dependencies = { 'lua' }")
    5.times { poll }
    assert_requested :get, "#{@root}/demo-2-1.rockspec", times: 3
    assert_equal 998, @registry.packages.sole.versions.active.sole.dependencies.count
  end

  test "a rockspec whose saved JSON is over 256 kilobytes counts as unreadable" do
    manifest("1-1")
    rockspec("1-1", "description = { detailed = '' }")
    poll
    saved = @registry.packages.sole.versions.sole.metadata.except("architectures")
    room = 256.kilobytes - JSON.generate(saved).bytesize

    manifest("1-1", "2-1", "3-1", "4-1")
    rockspec("2-1", "description = { detailed = '#{"x" * room}' }")
    rockspec("3-1", "description = { detailed = '#{"x" * (room + 1)}' }")
    rockspec("4-1", "description = { detailed = '#{"\u0001" * 50_000}' }")
    5.times { poll }
    assert_requested :get, "#{@root}/demo-3-1.rockspec", times: 3
    assert_requested :get, "#{@root}/demo-4-1.rockspec", times: 3
    assert_equal %w[1-1 2-1], @registry.packages.sole.versions.active.pluck(:number).sort
  end

  test "a relisted version starts with a new set of attempts" do
    manifest("1-1", "2-1")
    rockspec("1-1", "")
    rockspec("2-1", "source.url = version:lower()")
    4.times { poll }
    manifest("1-1")
    poll
    manifest("1-1", "2-1")
    rockspec("2-1", "")
    poll
    assert_equal %w[1-1 2-1], @registry.packages.sole.versions.active.pluck(:number).sort
  end

  def poll
    @registry.sync_recently_updated_packages_async
    names = SyncPackageWorker.jobs.map { |job| job["args"][1] }
    SyncPackageWorker.clear
    names.each { |name| SyncPackageWorker.new.perform(@registry.id, name, true) }
  end

  test "refreshes known releases when failures outnumber the read limit" do
    assert_refresh_after_failures(26) { { status: 503 } }
  end

  test "refreshes known releases when a failed read uses the remaining time" do
    assert_refresh_after_failures(2) do
      travel 61.seconds
      { status: 503 }
    end
  end

  def assert_refresh_after_failures(count, &response)
    numbers = (1..count).map { |i| "#{i}-1" }
    manifest("42-1", *numbers)
    numbers.each { |number| stub_request(:get, "#{@root}/demo-#{number}.rockspec").to_return(&response) }
    rockspec("42-1", "description = { summary = 'old' }")
    @registry.sync_recently_updated_packages_async
    assert_equal "old", @registry.sync_package("demo").description

    rockspec("42-1", "description = { summary = 'new' }")
    4.times do
      @registry.sync_recently_updated_packages_async
      @registry.sync_package("demo", force: true)
    end
    assert_equal "new", @registry.packages.sole.description
  end

  test "unchanged polls advance through all active packages" do
    names = %w[alpha beta gamma omega]
    repository = names.index_with { { "1-1" => [{ arch: "rockspec" }] } }
    stub_request(:get, "#{@root}/manifest.json").to_return(body: { repository: repository }.to_json)
    @registry.sync_recently_updated_packages_async
    names.each { |name| @registry.packages.create!(name: name, ecosystem: "luarocks") }

    [names.first(3), names.last(1)].each do |group|
      SyncPackageWorker.clear
      @registry.sync_recently_updated_packages_async
      assert_equal group, SyncPackageWorker.jobs.map { |job| job["args"][1] }
    end
  end

  test "polls include deleted names, deleted versions and restorations" do
    manifest("1-1", "2-1")
    rockspec("1-1", "description = { summary = 'first' }")
    rockspec("2-1", "")
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    assert @ecosystem.package_metadata("demo")
    manifest("1-1")
    assert_equal ["demo"], @ecosystem.recently_updated_package_names
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo", force: true)
    assert_equal ["1-1"], package.versions.active.pluck(:number)
    assert_equal "first", package.reload.description

    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    assert_includes @ecosystem.recently_updated_package_names, "demo"
    2.times { @registry.sync_recently_updated_packages_async }
    package.update_column(:last_synced_at, nil)
    refute @registry.sync_package("demo", force: true)
    assert_equal "removed", package.reload.status
    assert package.last_synced_at
    assert_empty package.versions.active

    manifest("2-1")
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo", force: true)
    assert_nil package.reload.status
    assert_equal ["2-1"], package.versions.active.pluck(:number)
  end

  test "an unchanged manifest retries suppressed jobs and refreshes existing records" do
    date = "Tue, 22 Dec 2026 13:17:00 GMT"
    stub_request(:get, "#{@root}/manifest.json").to_return(
      body: file_fixture("luarocks/manifest.json").read, headers: { "Last-Modified" => date }
    )
    blocked = [@registry.id, "rocks.nvim", true]
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "luasocket", true], blocked]).returns(["id", nil])
    @registry.sync_recently_updated_packages_async
    unchanged = stub_request(:get, "#{@root}/manifest.json").with(headers: { "If-Modified-Since" => date }).to_return(status: 304)
    SyncPackageWorker.expects(:perform_bulk).with([blocked]).returns(["accepted"])
    @registry.sync_recently_updated_packages_async
    @registry.packages.create!(name: "luasocket", ecosystem: "luarocks", last_synced_at: Time.current)
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "luasocket", true]]).returns(["refresh"])
    @registry.sync_recently_updated_packages_async
    assert_requested unchanged, times: 2
  end

  test "cache eviction cannot authorize stale package reads or replay a full import" do
    manifest("1-1")
    stale = Registry.find(@registry.id)
    @registry.sync_recently_updated_packages_async
    @cache.clear
    SyncPackageWorker.expects(:perform_bulk).never
    stale.sync_recently_updated_packages_async
    @cache.clear
    manifest("2-1")
    assert_raises(Registry::ConcurrentPackageSync) { Registry.find(@registry.id).sync_package("demo", force: true) }
  end

  test "reordering the manifest keeps in-flight work valid" do
    arches = [{ arch: "rockspec" }, { arch: "src" }]
    repository = { "demo" => { "1-1" => arches, "2-1" => arches }, "other" => { "1-1" => arches } }
    stub_request(:get, "#{@root}/manifest.json").to_return(body: { repository: repository }.to_json)
    rockspec("1-1", "")
    rockspec("2-1", "")
    @registry.sync_recently_updated_packages_async
    worker = Registry.find(@registry.id)
    arches.reverse!.push(arches.first)
    repository = repository.to_a.reverse.to_h { |name, versions| [name, versions.to_a.reverse.to_h] }
    stub_request(:get, "#{@root}/manifest.json").to_return(body: { repository: repository }.to_json)
    @registry.sync_recently_updated_packages_async
    assert_equal 2, worker.sync_package("demo", force: true).versions.count
  end

  test "a partial manifest or incomplete enqueue cannot replace a valid snapshot" do
    manifest("1-1")
    @registry.sync_recently_updated_packages_async
    metadata = @registry.reload.metadata
    valid = file_fixture("luarocks/manifest.json").read
    [
      [304, ""], [200, "{broken"], [200, "[]"], [200, " " * 8.megabytes + valid],
      [206, valid], [200, '{"repository":{}}'], [200, '{"repository":1}'], [200, '{"repository":{"demo":1}}'],
      [200, '{"repository":{"demo":{},"other":{"1-1":[{"arch":"rockspec"}]}}}'],
      [200, '{"repository":{"../demo":{"1-1":[{"arch":"rockspec"}]}}}'],
      [200, '{"repository":{"demo":{"../1-1":[{"arch":"rockspec"}]}}}'],
      [200, '{"repository":{"demo":{"1-1":[{"arch":"rockspec"},{"arch":3}]}}}'],
      [200, '{"repository":{"demo":{"1-1":[{"arch":"rockspec"},{"arch":"bad/arch"}]}}}'],
      [200, '{"repository":{"demo":{"1-1":[]}}}']
    ].each do |status, body|
      @cache.clear
      stub_request(:get, "#{@root}/manifest.json").to_return(status: status, body: body)
      assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
    end
    manifest("2-1")
    SyncPackageWorker.expects(:perform_bulk).returns([])
    assert_raises(RuntimeError) { @registry.sync_recently_updated_packages_async }
    assert_equal metadata, @registry.reload.metadata
  end

  test "skips entries with an unexpected name or version and imports the others" do
    release = [{ arch: "rockspec" }]
    stub_request(:get, "#{@root}/manifest.json").to_return(body: {
      repository: {
        "_demo" => { "1-1" => release }, "byte" => { "1-1" => release },
        "demo" => { "1-1" => release, "_1-1" => release, "byte-1" => release, "1" * 256 => release }, "other" => { "-1" => release },
        "d" * 256 => { "1-1" => release }
      }
    }.to_json.gsub("byte", "byte\xFF"))
    @registry.sync_recently_updated_packages_async
    assert_equal ["demo"], SyncPackageWorker.jobs.map { |job| job["args"][1] }
    assert_equal ["1-1"], @registry.ecosystem_instance.package_index["demo"].keys
  end

  test "a cold poll compares saved architectures and preserves unchanged releases" do
    manifest("1-1")
    rockspec("1-1", "")
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    @cache.clear
    original = { "1-1" => [{ arch: "rockspec" }] }
    stub_request(:get, "#{@root}/manifest.json").to_return(body: { repository: { demo: original, added: original } }.to_json)
    assert_equal ["added"], @ecosystem.recently_updated_package_names
    stub_request(:get, "#{@root}/manifest.json").to_return(body: {
      repository: { demo: { "1-1" => [{ arch: "rockspec" }, { arch: "all" }] } }
    }.to_json)
    @cache.clear
    assert_equal ["demo"], @ecosystem.recently_updated_package_names
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo", force: true)
    assert_equal "#{@root}/demo-1-1.all.rock", package.versions.sole.download_url
  end

  test "a stale sync cannot write over a correction to the same manifest" do
    manifest("1-1")
    rockspec("1-1", "dependencies = { 'old' }")
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    worker = Registry.find(@registry.id)
    assert worker.ecosystem_instance.package_metadata("demo")
    rockspec("1-1", "dependencies = { 'new' }")
    @registry.sync_package("demo", force: true)

    assert_raises(Registry::ConcurrentPackageSync) { worker.sync_package("demo", force: true) }
    assert_equal ["new"], package.versions.sole.dependencies.pluck(:package_name)
  end

  test "a worker started before the new snapshot commits retries missing and existing names" do
    manifest("1-1")
    rockspec("1-1", "")
    @registry.sync_recently_updated_packages_async
    existing = Registry.find(@registry.id)
    missing = Registry.find(@registry.id)
    unavailable = Registry.find(@registry.id)
    assert_equal ["demo"], unavailable.all_package_names
    assert existing.ecosystem_instance.package_metadata("demo")
    refute missing.ecosystem_instance.package_metadata("luasocket")
    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    @registry.sync_recently_updated_packages_async

    assert_raises(Registry::ConcurrentPackageSync) { missing.sync_package("luasocket", force: true) }
    assert_raises(Registry::ConcurrentPackageSync) { existing.sync_package("demo", force: true) }
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 503)
    assert_raises(Registry::ConcurrentPackageSync) { unavailable.sync_package("demo", force: true) }
    assert_empty @registry.packages.reload
  end

  test "a stale status check cannot remove a restored package" do
    manifest("1-1")
    rockspec("1-1", "")
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    @registry.sync_recently_updated_packages_async
    stale = Registry.find(@registry.id)
    refute stale.ecosystem_instance.package_metadata("demo")
    manifest("1-1", "2-1")
    rockspec("2-1", "")
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo", force: true)

    assert_raises(Registry::ConcurrentPackageSync) { stale.packages.find(package.id).check_status }
    assert_nil package.reload.status
    assert_equal 2, package.versions.active.count
  end

  test "a concurrent poll cannot erase pending work when the manifest is unchanged" do
    manifest("1-1")
    SyncPackageWorker.expects(:perform_bulk).with([[@registry.id, "demo", true]]).times(3).returns([nil], [nil], ["accepted"])
    @registry.sync_recently_updated_packages_async
    during_next_lock(stale = Registry.find(@registry.id)) { @registry.sync_recently_updated_packages_async }
    stale.sync_recently_updated_packages_async
    @registry.sync_recently_updated_packages_async
  end

  test "a concurrent poll cannot restore an older manifest" do
    manifest("1-1")
    during_next_lock(stale = Registry.find(@registry.id)) do
      manifest("2-1")
      @registry.sync_recently_updated_packages_async
    end

    assert_raises(Registry::ConcurrentPackageSync) { stale.sync_recently_updated_packages_async }
    assert_equal ["2-1"], Registry.find(@registry.id).ecosystem_instance.package_index["demo"].keys
  end

  def during_next_lock(registry, &callback)
    registry.define_singleton_method(:with_lock) do |*args, &block|
      pending, callback = callback, nil
      pending&.call
      super(*args, &block)
    end
  end

  test "keeps pending work out of the public registry metadata" do
    manifest("1-1", "2-1")
    rockspec("2-1", "")
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 503)
    SyncPackageWorker.stubs(:perform_bulk).returns([nil])
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo")
    @registry.sync_recently_updated_packages_async

    metadata = @registry.reload.metadata
    assert_equal ["luarocks"], metadata.keys
    assert_equal %w[after revision], metadata["luarocks"].keys.sort
    other = Registry.create!(name: "rocks.example.org", url: "https://rocks.example.org", ecosystem: "luarocks").ecosystem_instance
    assert_empty other.pending_versions("demo")
    refute REDIS.exists?(other.pending_names_key)
  end

  test "a poll after Redis is emptied finds the missing versions again" do
    manifest("1-1", "2-1")
    rockspec("2-1", "")
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 503)
    @registry.sync_recently_updated_packages_async
    @registry.sync_package("demo")
    REDIS.del(@ecosystem.pending_names_key, @ecosystem.pending_versions_key)

    assert_equal ["demo"], @ecosystem.recently_updated_package_names
    @registry.sync_recently_updated_packages_async
    assert_empty @ecosystem.recently_updated_package_names
  end

  test "respects rates lower than one job per period" do
    @registry.update!(rate_limit: 0.0005)
    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    freeze_time do
      @registry.sync_recently_updated_packages_async
      jobs = SyncPackageWorker.jobs
      assert_equal %w[luasocket rocks.nvim], jobs.map { |job| job["args"][1] }
      assert_equal [0, 2000], jobs.map { |job| ((job["at"] || Time.now.to_f) - Time.now.to_f).round }
    end
  end

  test "retries the first failed rockspec instead of recording an empty package" do
    manifest("1-1")
    @registry.sync_recently_updated_packages_async
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 404)
    refute @registry.sync_package("demo")
    assert_empty @registry.packages
    refute @registry.sync_package("demo")
    assert_requested :get, "#{@root}/demo-1-1.rockspec", times: 2

    SyncPackageWorker.clear
    @registry.sync_recently_updated_packages_async
    assert_equal [@registry.id, "demo", true], SyncPackageWorker.jobs.sole["args"]
    rockspec("1-1", "test_dependencies = { 'busted' }")
    assert_equal "test", @registry.sync_package("demo").versions.sole.dependencies.sole.kind
    assert_empty @ecosystem.pending_versions("demo")
  end

  test "a failed first read cannot requeue work another worker has completed" do
    manifest("1-1")
    rockspec("1-1", "")
    @registry.sync_recently_updated_packages_async
    stale = Registry.find(@registry.id)
    current = @registry
    stale.ecosystem_instance.define_singleton_method(:rockspec) do |name, _number|
      current.sync_package(name)
      nil
    end
    refute stale.sync_package("demo")
    assert_equal 1, @registry.packages.sole.versions.active.count
    assert_empty @ecosystem.pending_versions("demo")
  end

  test "a failed import is no longer retried when the package leaves the root" do
    manifest("1-1")
    @registry.sync_recently_updated_packages_async
    stub_request(:get, "#{@root}/demo-1-1.rockspec").to_return(status: 503)
    refute @registry.sync_package("demo")
    SyncPackageWorker.clear
    stub_request(:get, "#{@root}/manifest.json").to_return(body: file_fixture("luarocks/manifest.json").read)
    @registry.sync_recently_updated_packages_async
    refute @registry.sync_package("demo")
    SyncPackageWorker.clear
    @registry.sync_recently_updated_packages_async
    assert_empty SyncPackageWorker.jobs
  end

  test "removes a delisted version even if its replacement cannot be fetched yet" do
    manifest("1-1")
    rockspec("1-1", "description = { summary = 'keep this until replaced' }")
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    manifest("2-1")
    @registry.sync_recently_updated_packages_async
    stub_request(:get, "#{@root}/demo-2-1.rockspec").to_return(status: 503)
    @registry.sync_package("demo", force: true)
    assert_empty package.versions.active
    assert_equal "keep this until replaced", package.reload.description
    assert_nil package.status
    rockspec("2-1", "description = { summary = 'new release' }")
    @registry.sync_package("demo", force: true)
    assert_equal "new release", package.reload.description
    assert_equal "2-1", package.versions.active.sole.number
  end

  test "a delayed rockspec cannot consume the entire job budget" do
    manifest("1-1", "2-1")
    rockspec("1-1", "")
    stub_request(:get, "#{@root}/demo-2-1.rockspec").to_return do
      travel 2.minutes
      { body: "package='demo' version='2-1' source={url='https://example.org'}" }
    end
    @registry.sync_recently_updated_packages_async
    package = @registry.sync_package("demo")
    assert_equal ["2-1"], package.versions.pluck(:number)
    assert_not_requested :get, "#{@root}/demo-1-1.rockspec"
    @registry.sync_package("demo", force: true)
    assert_equal 2, package.versions.active.count
  end
end

class LuarocksCommitTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "sync callbacks run only after commit" do
    provider = Registry.new(ecosystem: "luarocks").ecosystem_instance
    events = []
    Registry.transaction do
      provider.after_package_sync { events << :committed }
      assert_empty events
    end
    Registry.transaction do
      provider.after_package_sync { events << :rolled_back }
      raise ActiveRecord::Rollback
    end
    assert_equal [:committed], events
  end
end
