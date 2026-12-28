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

  test 'failed saves stay eligible for the next refresh' do
    stub_request(:get, @package.advisories_api_url).to_return(body: [@advisory].to_json)
    Package.any_instance.stubs(:update).returns(false)
    UpdateAdvisoriesWorker.new.perform(@package.id)
    assert_equal [@package.id], refresh(@advisory)
  end
end
