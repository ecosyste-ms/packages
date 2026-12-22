require 'test_helper'
require 'rake'

class DistroReleasesRakeTest < ActiveSupport::TestCase
  def check_releases
    task = Rake::Task['distro:check_releases']
    task.reenable
    task.invoke
    0
  rescue SystemExit => e
    e.status
  end

  def stub_feed(product, releases)
    rows = releases.map { |name| { name: name, releaseDate: '2026-01-01' } }
    stub_request(:get, "https://endoflife.date/api/v1/products/#{product}/")
      .to_return(body: { result: { releases: rows } }.to_json)
  end

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('distro:check_releases')
    {
      'alpine' => %w[3.25 3.24 3.2], 'nura' => %w[26.12 26.06], 'nixos' => %w[26.05],
      'ubuntu' => %w[26.10 20.10], 'debian' => %w[13], 'freebsd' => %w[14.5 15.1],
      'netbsd' => %w[10 11], 'openbsd' => %w[8.0]
    }.each { |product, versions| stub_feed(product, versions) }
  end

  test 'current seeds cover published releases within the tracked range' do
    assert_output(/All tracked distro releases are seeded/) { assert_equal 0, check_releases }
  end

  test 'reports missing releases and skips future releases and release candidates' do
    releases = [
      { name: '3.27', releaseDate: '2099-01-01' },
      { name: '3.26', releaseDate: '2026-01-01' }
    ]
    stub_request(:get, 'https://endoflife.date/api/v1/products/alpine/')
      .to_return(body: { result: { releases: releases } }.to_json)
    stub_feed('freebsd', %w[17.0-rc1 16.1 16.0 15.2])
    out, = capture_io { assert_equal 1, check_releases }
    assert_includes out, '- [ ] alpine `3.26` ([release feed](https://endoflife.date/api/v1/products/alpine/))'
    assert_includes out, '- [ ] freebsd `16`'
    refute_includes out, '3.27'
  end

  test 'feed errors alone leave the issue body empty' do
    stub_feed('alpine', [])
    out, err = capture_io { assert_equal 2, check_releases }
    assert_empty out
    assert_includes err, 'Could not check alpine'
  end

  test 'feed errors are distinct from missing releases and other feeds still run' do
    stub_feed('alpine', [])
    stub_request(:get, 'https://endoflife.date/api/v1/products/nixos/').to_return(status: 503)
    stub_feed('openbsd', %w[8.1])
    out, err = capture_io { assert_equal 2, check_releases }
    assert_includes err, 'Could not check alpine'
    assert_includes err, 'Could not check nixpkgs'
    assert_includes out, '- [ ] openbsd `8.1`'
  end
end
