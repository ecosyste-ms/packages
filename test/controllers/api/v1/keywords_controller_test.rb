require 'test_helper'

class ApiV1KeywordsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @registry = Registry.create(name: 'crates.io', url: 'https://crates.io', ecosystem: 'cargo')
    @registry.packages.create!(name: 'a', ecosystem: 'cargo', keywords: %w[cli json])
    @registry.packages.create!(name: 'b', ecosystem: 'cargo', keywords: %w[cli yaml])
  end

  test 'compact keyword responses keep related keywords and only trim the packages' do
    path = api_v1_keyword_path(id: 'cli')
    get path
    full = response.parsed_body
    etag = response.headers.fetch('ETag')

    assert_no_queries_match(/FROM "(maintainerships|maintainers)"/) do
      get path, params: {compact: true}, headers: {'If-None-Match' => etag}
    end
    assert_response :success
    body = response.parsed_body
    assert_equal full.except('packages'), body.except('packages')
    assert_equal full.fetch('packages').pluck('id'), body.fetch('packages').pluck('id')
    assert body.fetch('packages').all? { |row| row.key?('package_url') && !row.key?('metadata') }

    get path, params: {compact: true}, headers: {'If-None-Match' => response.headers.fetch('ETag')}
    assert_response :not_modified
  end

  test 'keyword pages follow package ID order in both response formats' do
    ids = @registry.packages.order(:id).pluck(:id)
    @registry.packages.find(ids.first).touch

    [false, true].each do |compact|
      pages = [1, 2].flat_map do |page|
        get api_v1_keyword_path(id: 'cli'), params: {compact: compact, page: page, per_page: 1}
        assert_response :success
        response.parsed_body.fetch('packages').pluck('id')
      end
      assert_equal ids, pages
    end
  end

  test 'show returns packages and related keywords for a keyword' do
    get api_v1_keyword_path(id: 'cli')
    assert_response :success

    body = Oj.load(@response.body)
    assert_equal 2, body['packages'].length
    related = body['related_keywords'].map { |k| k['name'] }
    assert_includes related, 'json'
    assert_includes related, 'yaml'
    refute_includes related, 'cli'
  end
end
