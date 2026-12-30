require "test_helper"

class CargoTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.new(default: true, name: 'Crates.io', url: 'https://crates.io', ecosystem: 'Cargo')
    @ecosystem = Ecosystem::Cargo.new(@registry)
    @package = Package.new(ecosystem: 'Cargo', name: 'rand')
    @version = @package.versions.build(number: '0.8.5')
    @maintainer = @registry.maintainers.build(login: 'foo')
    @ecosystem.stubs(:sleep)
  end

  test 'registry_url' do
    registry_url = @ecosystem.registry_url(@package)
    assert_equal registry_url, 'https://crates.io/crates/rand/'
  end

  test 'registry_url with version' do
    registry_url = @ecosystem.registry_url(@package, @version)
    assert_equal registry_url, 'https://crates.io/crates/rand/0.8.5'
  end

  test 'download_url' do
    download_url = @ecosystem.download_url(@package, @version)
    assert_equal download_url, 'https://static.crates.io/crates/rand/rand-0.8.5.crate'
  end

  test 'documentation_url' do
    documentation_url = @ecosystem.documentation_url(@package)
    assert_equal documentation_url, "https://docs.rs/rand/"
  end

  test 'documentation_url with version' do
    documentation_url = @ecosystem.documentation_url(@package, @version.number)
    assert_equal documentation_url, "https://docs.rs/rand/0.8.5"
  end

  test 'install_command' do
    install_command = @ecosystem.install_command(@package)
    assert_equal install_command, 'cargo install rand'
  end

  test 'install_command with version' do
    install_command = @ecosystem.install_command(@package, @version.number)
    assert_equal install_command, 'cargo install rand --version 0.8.5'
  end

  test 'check_status_url' do
    check_status_url = @ecosystem.check_status_url(@package)
    assert_equal check_status_url, "https://crates.io/api/v1/crates/rand"
  end

  test 'purl' do
    purl = @ecosystem.purl(@package)
    assert_equal purl, 'pkg:cargo/rand'
    assert Purl.parse(purl)
  end

  test 'purl with version' do
    purl = @ecosystem.purl(@package, @version)
    assert_equal purl, 'pkg:cargo/rand@0.8.5'
    assert Purl.parse(purl)
  end

  test 'all_package_names' do
    stub_request(:get, "https://crates.io/api/v1/crates?page=1&per_page=100")
      .to_return({ status: 200, body: file_fixture('cargo/crates') })
    stub_request(:get, "https://crates.io/api/v1/crates?page=2&per_page=100")
      .to_return({ status: 200, body: file_fixture('cargo/crates2') })
    all_package_names = @ecosystem.all_package_names
    assert_equal all_package_names.length, 100
    assert_equal all_package_names.last, 'aba-cache'
  end

  test 'recently_updated_package_names' do
    stub_request(:get, "https://crates.io/api/v1/summary")
      .to_return({ status: 200, body: file_fixture('cargo/summary') })
    recently_updated_package_names = @ecosystem.recently_updated_package_names
    assert_equal recently_updated_package_names.length, 20
    assert_equal recently_updated_package_names.last, 'findsrouce'
  end

  def stub_crate(name, fixture = name)
    stub_request(:get, "https://crates.io/api/v1/crates/#{name}?include=keywords,categories")
      .to_return({ status: 200, body: file_fixture("cargo/#{fixture}") })
    stub_request(:get, "https://crates.io/api/v1/crates/#{name}/versions?per_page=100&sort=date")
      .to_return({ status: 200, body: file_fixture("cargo/#{fixture}_versions") })
  end

  test 'package_metadata follows meta.next_page to collect every version' do
    stub_crate('parameters_lib')
    versions = JSON.parse(file_fixture('cargo/parameters_lib_versions').read)['versions']
    stub_request(:get, "https://crates.io/api/v1/crates/parameters_lib/versions?per_page=100&sort=date")
      .to_return({ status: 200, body: { versions: versions.first(2), meta: { total: 4, next_page: '?per_page=100&sort=date&seek=abc' } }.to_json })
    stub_request(:get, "https://crates.io/api/v1/crates/parameters_lib/versions?per_page=100&sort=date&seek=abc")
      .to_return({ status: 200, body: { versions: versions.last(2), meta: { total: 4, next_page: nil } }.to_json })
    @ecosystem.expects(:sleep).with(1).twice

    package_metadata = @ecosystem.package_metadata('parameters_lib')

    assert_equal ["0.2.2", "0.1.0", "0.1.0-dev.2", "0.1.0-dev.1"], package_metadata[:versions].map { |v| v['num'] }
  end

  test 'package_metadata raises when a versions page fails' do
    stub_crate('parameters_lib')
    versions = JSON.parse(file_fixture('cargo/parameters_lib_versions').read)['versions']
    stub_request(:get, "https://crates.io/api/v1/crates/parameters_lib/versions?per_page=100&sort=date")
      .to_return({ status: 200, body: { versions: versions.first(2), meta: { total: 4, next_page: '?per_page=100&sort=date&seek=abc' } }.to_json })
    stub_request(:get, "https://crates.io/api/v1/crates/parameters_lib/versions?per_page=100&sort=date&seek=abc")
      .to_return({ status: 503, body: { errors: [{ detail: 'Service unavailable' }] }.to_json })

    error = assert_raises(Ecosystem::Cargo::VersionsUnavailable) { @ecosystem.package_metadata('parameters_lib') }
    assert_instance_of Ecosystem::Cargo::VersionsUnavailable, error
    assert_equal 'parameters_lib?per_page=100&sort=date&seek=abc returned HTTP 503', error.message
  end

  test 'package_metadata raises RateLimited when crates.io returns 429' do
    stub_crate('parameters_lib')
    stub_request(:get, "https://crates.io/api/v1/crates/parameters_lib/versions?per_page=100&sort=date")
      .to_return({ status: 429, body: { errors: [{ detail: 'Too many requests' }] }.to_json })

    error = assert_raises(Ecosystem::Cargo::RateLimited) { @ecosystem.package_metadata('parameters_lib') }
    assert_equal 'parameters_lib?per_page=100&sort=date returned HTTP 429', error.message
  end

  test 'package_metadata is false for a missing crate' do
    stub_request(:get, "https://crates.io/api/v1/crates/nope?include=keywords,categories")
      .to_return({ status: 404, body: { errors: [{ detail: 'crate `nope` does not exist' }] }.to_json })

    assert_equal false, @ecosystem.package_metadata('nope')
  end

  test 'package_metadata' do
    stub_crate('parameters_lib')
    package_metadata = @ecosystem.package_metadata('parameters_lib')
    
    assert_equal package_metadata[:name], "parameters_lib"
    assert_equal package_metadata[:description], "Parameters Library"
    assert_equal package_metadata[:homepage], "https://github.com/TheFox/parameters-rust"
    assert_equal package_metadata[:licenses], "MIT"
    assert_equal package_metadata[:repository_url], "https://github.com/TheFox/parameters-rust"
    assert_equal package_metadata[:keywords_array], ["env", "variables"]
    assert_equal package_metadata[:downloads], 797
    assert_equal package_metadata[:downloads_period], 'total'
    assert_equal package_metadata[:metadata], {:categories=>["parsing", "filesystem", "config", "command-line-interface"]}
  end

  test 'versions_metadata' do
    stub_crate('parameters_lib')
    package_metadata = @ecosystem.package_metadata('parameters_lib')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)

    assert_equal versions_metadata, [{:number=>"0.2.2",
    :published_at=>"2022-03-29T13:35:06.927472+00:00",
    :status=>nil,
    :integrity=>"sha256-bced3bcb3f52104ec2c5d32d23b0b76fb4079a3567025f64ef500082bc29f2c3",
    :metadata=>
     {:uuid=>523961,
      :downloads=>473,
      :published_by=>
       {"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4",
        "id"=>65133,
        "login"=>"TheFox",
        "name"=>"Christian Mayer",
        "url"=>"https://github.com/TheFox"},
      :checksum=>"bced3bcb3f52104ec2c5d32d23b0b76fb4079a3567025f64ef500082bc29f2c3",
      :size=>nil,
      :license=>"MIT",
      :crate_size=>3200,
      :rust_version=>nil,
      :features=>{},
      :yanked=>false,
      :yank_message=>nil,
      :dl_path=>"/api/v1/crates/parameters_lib/0.2.2/download",
      :audit_actions=>[{"action"=>"publish", "time"=>"2022-03-29T13:35:06.927472+00:00", "user"=>{"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4", "id"=>65133, "login"=>"TheFox", "name"=>"Christian Mayer", "url"=>"https://github.com/TheFox"}}],
      :lib_links=>nil,
      :has_lib=>nil,
      :bin_names=>nil,
      :edition=>nil}},
   {:number=>"0.1.0",
    :published_at=>"2022-03-24T16:19:57.595451+00:00",
    :status=>nil,
    :integrity=>"sha256-3c73ba40f4d2fc31375a39ce83d08695993f14c411f6907fe032535843811806",
    :metadata=>
     {:uuid=>521540,
      :downloads=>120,
      :published_by=>
       {"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4",
        "id"=>65133,
        "login"=>"TheFox",
        "name"=>"Christian Mayer",
        "url"=>"https://github.com/TheFox"},
      :checksum=>"3c73ba40f4d2fc31375a39ce83d08695993f14c411f6907fe032535843811806",
      :size=>nil,
      :license=>"MIT",
      :crate_size=>3033,
      :rust_version=>nil,
      :features=>{},
      :yanked=>false,
      :yank_message=>nil,
      :dl_path=>"/api/v1/crates/parameters_lib/0.1.0/download",
      :audit_actions=>[{"action"=>"publish", "time"=>"2022-03-24T16:19:57.595451+00:00", "user"=>{"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4", "id"=>65133, "login"=>"TheFox", "name"=>"Christian Mayer", "url"=>"https://github.com/TheFox"}}],
      :lib_links=>nil,
      :has_lib=>nil,
      :bin_names=>nil,
      :edition=>nil}},
   {:number=>"0.1.0-dev.2",
    :published_at=>"2022-03-24T16:08:54.337646+00:00",
    :status=>nil,
    :integrity=>"sha256-5f9bef8f40cfbd69b1cb8e9de369940adb6fc676dddcb878afcd5683f883e5de",
    :metadata=>
     {:uuid=>521537,
      :downloads=>100,
      :published_by=>
       {"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4",
        "id"=>65133,
        "login"=>"TheFox",
        "name"=>"Christian Mayer",
        "url"=>"https://github.com/TheFox"},
      :checksum=>"5f9bef8f40cfbd69b1cb8e9de369940adb6fc676dddcb878afcd5683f883e5de",
      :size=>nil,
      :license=>"MIT",
      :crate_size=>3039,
      :rust_version=>nil,
      :features=>{},
      :yanked=>false,
      :yank_message=>nil,
      :dl_path=>"/api/v1/crates/parameters_lib/0.1.0-dev.2/download",
      :audit_actions=>[{"action"=>"publish", "time"=>"2022-03-24T16:08:54.337646+00:00", "user"=>{"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4", "id"=>65133, "login"=>"TheFox", "name"=>"Christian Mayer", "url"=>"https://github.com/TheFox"}}],
      :lib_links=>nil,
      :has_lib=>nil,
      :bin_names=>nil,
      :edition=>nil}},
   {:number=>"0.1.0-dev.1",
    :published_at=>"2022-03-24T15:58:36.858899+00:00",
    :status=>nil,
    :integrity=>"sha256-dcd44068a1f7ff7a8069aab2b41c6c5f378806bf22119e399ca04e4da1633ab6",
    :metadata=>
     {:uuid=>521532,
      :downloads=>102,
      :published_by=>
       {"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4",
        "id"=>65133,
        "login"=>"TheFox",
        "name"=>"Christian Mayer",
        "url"=>"https://github.com/TheFox"},
      :checksum=>"dcd44068a1f7ff7a8069aab2b41c6c5f378806bf22119e399ca04e4da1633ab6",
      :size=>nil,
      :license=>"MIT",
      :crate_size=>3026,
      :rust_version=>nil,
      :features=>{},
      :yanked=>false,
      :yank_message=>nil,
      :dl_path=>"/api/v1/crates/parameters_lib/0.1.0-dev.1/download",
      :audit_actions=>[{"action"=>"publish", "time"=>"2022-03-24T15:58:36.858899+00:00", "user"=>{"avatar"=>"https://avatars.githubusercontent.com/u/353709?v=4", "id"=>65133, "login"=>"TheFox", "name"=>"Christian Mayer", "url"=>"https://github.com/TheFox"}}],
      :lib_links=>nil,
      :has_lib=>nil,
      :bin_names=>nil,
      :edition=>nil}}]
  end

  test 'short crate names use lowercase sparse index paths' do
    { 'A' => '1/a', 'cc' => '2/cc', 'Syn' => '3/s/syn' }.each do |crate, path|
      dep = { name: 'regex', req: '^1.5.0', kind: 'build', optional: true }
      stub_request(:get, "https://index.crates.io/#{path}").to_return(body: { name: crate, vers: '1.0.0', deps: [dep] }.to_json)
      assert_equal [{ package_name: 'regex', requirements: '^1.5.0', kind: 'build', optional: true, ecosystem: 'cargo' }],
                   @ecosystem.dependencies_metadata(crate, '1.0.0', nil)
    end
  end

  test 'a malformed release retries without losing valid siblings' do
    stub_request(:get, 'https://index.crates.io/ra/nd/rand').to_return(body: <<~INDEX)
      {"name":"rand","vers":"0.8.3","deps":[]}
      {"name":"rand","vers":"0.8.4","deps":[null]}
      {"name":"rand","vers":"0.8.5"
    INDEX
    metadata = {}
    assert_empty @ecosystem.dependencies_metadata('rand', '0.8.3', metadata)
    %w[0.8.4 0.8.5].each do |number|
      assert_raises(Ecosystem::Base::DependenciesUnavailable) { @ecosystem.dependencies_metadata('rand', number, metadata) }
    end
  end

  test 'index failures are shared within a sync and retried on the next one' do
    index = stub_request(:get, 'https://index.crates.io/ra/nd/rand').to_return(
      { status: 503 }, { body: '{"name":"rand","vers":"0.8.5","deps":[]}' }
    )
    metadata = {}
    %w[0.8.4 0.8.5].each do |number|
      assert_raises(Ecosystem::Base::DependenciesUnavailable) { @ecosystem.dependencies_metadata('rand', number, metadata) }
    end
    assert_requested index, times: 1
    assert_empty @ecosystem.dependencies_metadata('rand', '0.8.5', {})
  end

  test 'maintainer_url' do 
    assert_equal @ecosystem.maintainer_url(@maintainer), 'https://crates.io/users/foo'
  end

  test 'versions_metadata includes cargo specific fields' do
    stub_crate('parameters_lib')
    package_metadata = @ecosystem.package_metadata('parameters_lib')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    assert_equal first_version[:metadata][:features], {}
    assert_equal first_version[:metadata][:yanked], false
    assert_equal first_version[:metadata][:dl_path], "/api/v1/crates/parameters_lib/0.2.2/download"
    assert_equal first_version[:metadata][:audit_actions].first["action"], "publish"
    assert_nil first_version[:metadata][:rust_version]
  end

  test 'versions_metadata includes newer cargo api fields' do
    stub_crate('serde', 'serde_fresh')
    package_metadata = @ecosystem.package_metadata('serde')
    versions_metadata = @ecosystem.versions_metadata(package_metadata)
    
    first_version = versions_metadata.first
    assert_equal first_version[:metadata][:edition], "2018"
    assert_equal first_version[:metadata][:rust_version], "1.31"
    assert_equal first_version[:metadata][:has_lib], true
    assert_equal first_version[:metadata][:bin_names], []
    assert_nil first_version[:metadata][:yank_message]
    assert_nil first_version[:metadata][:lib_links]
    assert_equal first_version[:metadata][:features]["default"], ["std"]
  end

  test 'check_status reuses memoized metadata without extra HTTP request' do
    stub_crate('parameters_lib')

    package = Package.new(ecosystem: 'Cargo', name: 'parameters_lib')

    # Fetch metadata first to populate the cache
    @ecosystem.package_metadata('parameters_lib')

    # check_status should reuse cached data
    status = @ecosystem.check_status(package)
    assert_nil status

    # The API should only have been called once (for the initial fetch)
    assert_requested(:get, "https://crates.io/api/v1/crates/parameters_lib?include=keywords,categories", times: 1)
  end
end
