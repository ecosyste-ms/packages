require 'test_helper'
require 'rake'

class DistroReleasesRakeTest < ActiveSupport::TestCase
  def check_releases(*args)
    task = Rake::Task['distro:check_releases']
    task.reenable
    task.invoke(*args)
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
      'alpine' => %w[3.24 3.2], 'nura' => %w[26.06], 'nixos' => %w[26.05],
      'ubuntu' => %w[26.10 20.10], 'debian' => %w[13], 'freebsd' => %w[14.5 15.1],
      'netbsd' => %w[10 11], 'openbsd' => %w[8.0]
    }.each { |product, versions| stub_feed(product, versions) }
  end

  test 'current seeds cover published releases within the tracked range' do
    assert_output(/All tracked distro releases are seeded/) { assert_equal 0, check_releases }
  end

  test 'reports missing releases and skips future releases and release candidates' do
    releases = [
      { name: '3.26', releaseDate: '2099-01-01' },
      { name: '3.25', releaseDate: '2026-01-01' }
    ]
    stub_request(:get, 'https://endoflife.date/api/v1/products/alpine/')
      .to_return(body: { result: { releases: releases } }.to_json)
    stub_feed('freebsd', %w[17.0-rc1 16.1 16.0 15.2])
    out, = capture_io { assert_equal 1, check_releases }
    assert_includes out, 'alpine missing from seeds: 3.25 ('
    assert_includes out, 'freebsd missing from seeds: 16 ('
    refute_includes out, '3.26'
  end

  test 'feed errors are distinct from missing releases and other feeds still run' do
    stub_feed('alpine', [])
    stub_request(:get, 'https://endoflife.date/api/v1/products/nixos/').to_return(status: 503)
    stub_feed('openbsd', %w[8.1])
    out, err = capture_io { assert_equal 2, check_releases }
    assert_includes err, 'Could not check alpine'
    assert_includes err, 'Could not check nixpkgs'
    assert_includes out, 'openbsd missing from seeds: 8.1'
  end

  test 'issue reporting creates one checklist and appends only new findings on later runs' do
    ENV.stubs(:fetch).with('GITHUB_REPOSITORY').returns('example/packages')
    ENV.stubs(:fetch).with('GH_TOKEN').returns('workflow-token')
    endpoint = 'https://api.github.com/repos/example/packages/issues'
    query = { state: 'open', creator: 'github-actions[bot]', per_page: '100', page: '1' }
    issues = []
    stub_request(:get, endpoint).with(query: query).to_return { { body: issues.to_json } }
    created = stub_request(:post, endpoint).with(headers: { 'Authorization' => 'Bearer workflow-token' }).to_return do |request|
      issues << JSON.parse(request.body).merge('number' => 7, 'html_url' => 'https://github.com/example/packages/issues/7')
      { status: 201, body: issues.first.to_json }
    end

    stub_feed('openbsd', %w[8.1])
    stub_feed('alpine', [])
    capture_io { assert_equal 2, check_releases('issue') }
    issue = issues.fetch(0)
    assert_includes issue.fetch('body'), 'openbsd `8.1`'
    refute_includes issue.fetch('body'), 'alpine'
    issue['body'] = issue.fetch('body').sub('[ ]', '[x]') + "\n\nMaintainer note."
    capture_io { assert_equal 2, check_releases('issue') }

    previous = issue.fetch('body')
    updated = stub_request(:patch, "#{endpoint}/7").to_return do |request|
      issue.merge!(JSON.parse(request.body))
      { body: issue.to_json }
    end
    stub_feed('alpine', %w[3.25])
    capture_io { assert_equal 1, check_releases('issue') }
    assert_includes issue.fetch('body'), previous
    assert_includes issue.fetch('body'), 'alpine `3.25`'
    assert_equal 1, issue.fetch('body').scan('openbsd `8.1`').size
    assert_requested created, times: 1
    assert_requested updated, times: 1
  end

  test 'an unavailable feed alone does not publish an issue' do
    stub_feed('alpine', [])
    capture_io { assert_equal 2, check_releases('issue') }
    assert_not_requested :any, %r{https://api\.github\.com/}
  end
end
