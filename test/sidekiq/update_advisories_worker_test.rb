require 'test_helper'

class UpdateAdvisoriesWorkerTest < ActiveSupport::TestCase
  setup do
    UpdateAdvisoriesWorker.clear
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @registry = Registry.create!(name: 'rubygems.org', ecosystem: 'RubyGems', url: 'https://rubygems.org')
    @package = @registry.packages.create!(name: 'rack', ecosystem: 'rubygems')
    @advisory = {
      'uuid' => SecureRandom.uuid, 'updated_at' => '2026-12-27T12:00:00Z',
      'packages' => [{ 'ecosystem' => 'rubygems', 'package_name' => 'rack' }]
    }
  end

  teardown { UpdateAdvisoriesWorker.clear }

  def refresh(*advisories)
    UpdateAdvisoriesWorker.clear
    stub_request(:get, %r{advisories\.ecosyste\.ms/api/v1/advisories\?updated_after=})
      .to_return(body: advisories.to_json)
    Package.update_advisories
    UpdateAdvisoriesWorker.jobs.map { |job| job['args'].first }.sort
  end

  test 'the hourly task enqueues overlapping package lists once per registry' do
    mirror = Registry.create!(name: 'gem.coop', ecosystem: 'rubygems', url: 'https://gem.coop')
    mirrored = mirror.packages.create!(name: 'rack', ecosystem: 'rubygems')
    other = @registry.packages.create!(name: 'rails', ecosystem: 'rubygems')
    second = @advisory.merge('uuid' => SecureRandom.uuid, 'packages' => [
      { 'ecosystem' => 'RubyGems', 'package_name' => 'rack' },
      { 'ecosystem' => 'rubygems', 'package_name' => 'rails' }
    ])
    stub_request(:get, @package.advisories_api_url).to_return(body: [@advisory, second].to_json)

    assert_equal [@package.id, mirrored.id, other.id].sort, refresh(@advisory, second)
    UpdateAdvisoriesWorker.new.perform(@package.id)
    assert_equal [mirrored.id, other.id].sort, refresh(@advisory, second)
  end

  test 'only revisions confirmed by the worker suppress hourly jobs' do
    changed = @advisory.merge('updated_at' => '2026-12-27T13:00:00Z', 'title' => 'Revised')
    stub_request(:get, @package.advisories_api_url).to_return(
      { status: 503 }, { body: [@advisory].to_json }, { body: [changed].to_json }
    )
    worker = UpdateAdvisoriesWorker.new
    worker.perform(@package.id)
    assert_equal [@package.id], refresh(@advisory)
    worker.perform(@package.id)
    assert_empty refresh(@advisory)
    assert_equal [@package.id], refresh(changed)
    worker.perform(@package.id)
    assert_equal [changed], @package.reload.advisories
    assert_empty refresh(changed)
    assert_equal [@package.id], refresh(changed.except('updated_at'))
  end

  test 'a refresh after six hours picks up changes without a new advisory timestamp' do
    changed = @advisory.merge('blast_radius' => 42)
    stub_request(:get, @package.advisories_api_url).to_return(
      { body: [@advisory].to_json }, { body: [changed].to_json }
    )
    worker = UpdateAdvisoriesWorker.new
    worker.perform(@package.id)

    travel(6.hours - 1.minute) { assert_empty refresh(changed) }
    travel 6.hours + 1.minute do
      assert_equal [@package.id], refresh(changed)
      worker.perform(@package.id)
      assert_equal [changed], @package.reload.advisories
    end
  end

  test 'identical responses skip saving and direct refreshes still run' do
    @package.update!(advisories: [@advisory])
    stub_request(:get, @package.advisories_api_url).to_return(body: [@advisory].to_json)
    Package.any_instance.expects(:update).never
    UpdateAdvisoriesWorker.new.perform(@package.id)
    assert_empty refresh(@advisory)
    @package.update_advisories_async
    assert_equal [[@package.id]], UpdateAdvisoriesWorker.jobs.map { |job| job['args'] }
  end

  test 'repeat pings revalidate saved advisories without extending the full refresh interval' do
    url = @package.advisories_api_url
    full = stub_request(:get, url).with { |request| !request.headers.key?('If-None-Match') }
      .to_return(body: [@advisory].to_json, headers: { 'ETag' => 'W/"first"' })
    conditional = stub_request(:get, url).with(headers: { 'If-None-Match' => 'W/"first"' }).to_return(status: 304)
    worker = UpdateAdvisoriesWorker.new
    worker.perform(@package.id)
    Rails.cache.delete(@package.advisory_refresh_key)
    travel 5.hours do
      worker.perform(@package.id)
      assert_empty refresh(@advisory)
    end
    assert_requested conditional, times: 1
    assert_equal [@advisory], @package.reload.advisories

    travel 7.hours do
      assert_equal [@package.id], refresh(@advisory)
      worker.perform(@package.id)
    end
    assert_requested conditional, times: 1
    assert_requested full, times: 2
  end

  test 'a malformed advisory URL leaves the package eligible for retry' do
    stub_request(:get, @package.advisories_api_url).to_raise(URI::InvalidURIError)
    UpdateAdvisoriesWorker.new.perform(@package.id)
    assert_equal [@package.id], refresh(@advisory)
  end

  test 'a changed response replaces the validator and no-store clears it' do
    url = @package.advisories_api_url
    changed = @advisory.merge('title' => 'Revised')
    stub_request(:get, url).to_return(body: [@advisory].to_json, headers: { 'ETag' => '"one"' })
    stub_request(:get, url).with(headers: { 'If-None-Match' => '"one"' })
      .to_return(body: [changed].to_json, headers: { 'ETag' => '"two"' })
    stub_request(:get, url).with(headers: { 'If-None-Match' => '"two"' })
      .to_return(body: [changed].to_json, headers: { 'ETag' => '"two"', 'Cache-Control' => 'no-store' })
    worker = UpdateAdvisoriesWorker.new
    3.times { worker.perform(@package.id) }
    assert_equal [changed], @package.reload.advisories
    worker.perform(@package.id)
    assert_requested(:get, url, times: 2) { |request| !request.headers.key?('If-None-Match') }
    assert_requested :get, url, headers: { 'If-None-Match' => '"two"' }, times: 1
  end

  test 'a failed save cannot provide a validator for the next attempt' do
    stub_request(:get, @package.advisories_api_url).to_return(body: [@advisory].to_json, headers: { 'ETag' => '"failed"' })
    Package.any_instance.stubs(:update).returns(false)
    2.times { UpdateAdvisoriesWorker.new.perform(@package.id) }
    assert_not_requested :get, @package.advisories_api_url, headers: { 'If-None-Match' => '"failed"' }
  end

  test 'failed saves stay eligible for the next refresh' do
    stub_request(:get, @package.advisories_api_url).to_return(body: [@advisory].to_json)
    Package.any_instance.stubs(:update).returns(false)
    UpdateAdvisoriesWorker.new.perform(@package.id)
    assert_equal [@package.id], refresh(@advisory)
  end
end
