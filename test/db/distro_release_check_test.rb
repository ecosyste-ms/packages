require 'test_helper'
load Rails.root.join('bin/check-distro-releases')

class DistroReleaseCheckTest < ActiveSupport::TestCase
  def stub_feed(product, releases)
    rows = releases.map { |name| { name: name, releaseDate: '2026-01-01' } }
    stub_request(:get, "https://endoflife.date/api/v1/products/#{product}/")
      .to_return(body: { result: { releases: rows } }.to_json)
  end

  setup do
    {
      'alpine' => %w[3.24 3.2], 'nura' => %w[26.06], 'nixos' => %w[26.05],
      'ubuntu' => %w[26.10 20.10], 'debian' => %w[13], 'freebsd' => %w[14.5 15.1],
      'netbsd' => %w[10 11], 'openbsd' => %w[8.0]
    }.each { |product, versions| stub_feed(product, versions) }
  end

  test 'current seeds cover published releases within the tracked range' do
    assert_output(/All tracked distro releases are seeded/) { assert_equal 0, DistroReleaseCheck.run }
  end

  test 'reports missing releases and skips future releases and release candidates' do
    releases = [
      { name: '3.26', releaseDate: '2099-01-01' },
      { name: '3.25', releaseDate: '2026-01-01' }
    ]
    stub_request(:get, 'https://endoflife.date/api/v1/products/alpine/')
      .to_return(body: { result: { releases: releases } }.to_json)
    stub_feed('freebsd', %w[17.0-rc1 16.1 16.0 15.2])
    out, = capture_io { assert_equal 1, DistroReleaseCheck.run }
    assert_includes out, 'alpine missing from seeds: 3.25 ('
    assert_includes out, 'freebsd missing from seeds: 16 ('
    refute_includes out, '3.26'
  end

  test 'feed errors are distinct from missing releases and other feeds still run' do
    stub_feed('alpine', [])
    stub_request(:get, 'https://endoflife.date/api/v1/products/nixos/').to_return(status: 503)
    stub_feed('openbsd', %w[8.1])
    out, err = capture_io { assert_equal 2, DistroReleaseCheck.run }
    assert_includes err, 'Could not check alpine'
    assert_includes err, 'Could not check nixpkgs'
    assert_includes out, 'openbsd missing from seeds: 8.1'
  end
end
