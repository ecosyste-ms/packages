require 'test_helper'

class CleanupConanTest < ActiveSupport::TestCase
  setup do
    @registry = Registry.create!(name: 'conan.io', url: 'https://conan.io/center', ecosystem: 'conan')
    @output = StringIO.new
  end

  test 'clears recipe index metadata from existing packages' do
    Repository.create!(id: 12_345)
    package = @registry.packages.create!(name: 'zlib', ecosystem: 'conan', homepage: 'https://zlib.net',
      repository_url: 'https://github.com/conan-io/conan-center-index',
      repo_metadata: {'id' => 12_345, 'full_name' => 'conan-io/conan-center-index'})
    other = @registry.packages.create!(name: 'fmt', ecosystem: 'conan',
      repository_url: 'https://github.com/fmtlib/fmt',
      repo_metadata: {'full_name' => 'fmtlib/fmt'})
    assert_equal 12_345, package.repository_id

    stub_conan_sync

    result = Cleanup::Conan.new(@registry, dry_run: false, pause: 0, output: @output).run

    assert_equal 1, result[:processed]
    assert_empty result[:failures]
    assert result[:complete]
    assert_equal({}, package.reload.repo_metadata)
    assert_nil package.repository_id
    assert_equal '', package.repository_url
    assert_equal({'full_name' => 'fmtlib/fmt'}, other.reload.repo_metadata)
  end

  test 'clears recipe index metadata when the stored URL is already corrected' do
    Repository.create!(id: 12_345)
    package = @registry.packages.create!(name: 'zlib', ecosystem: 'conan', homepage: 'https://zlib.net',
      repository_url: '',
      repo_metadata: {'id' => 12_345, 'full_name' => 'conan-io/conan-center-index'})
    assert_equal 12_345, package.repository_id

    stub_conan_sync

    result = Cleanup::Conan.new(@registry, dry_run: false, pause: 0, output: @output).run

    assert_equal 1, result[:processed]
    assert_empty result[:failures]
    assert_equal({}, package.reload.repo_metadata)
    assert_nil package.repository_id
  end

  private

  def stub_conan_sync
    stub_request(:get, 'https://conan.io/api/search/all?topics=&licenses=')
      .to_return(status: 200, body: file_fixture('conan/search_all.json'))
    stub_request(:get, 'https://conan.io/api/package/zlib/use_it')
      .to_return(status: 200, body: '{}')
    %w[config.yml all/conanfile.py all/conandata.yml].each do |path|
      stub_request(:get, "#{Ecosystem::Conan::GITHUB_RAW_BASE}/zlib/#{path}")
        .to_return(status: 200, body: file_fixture("conan/zlib_#{File.basename(path)}"))
    end
  end
end
