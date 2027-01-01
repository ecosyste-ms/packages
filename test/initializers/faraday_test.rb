require 'test_helper'

class FaradayInitializerTest < ActiveSupport::TestCase
  test "sets default timeout on all Faraday connections" do
    conn = Faraday.new(url: 'https://example.com')
    assert_equal 5, conn.options.timeout
    assert_equal 2, conn.options.open_timeout
  end

  test "sets default timeout on the default connection" do
    assert_equal 5, Faraday.default_connection.options.timeout
    assert_equal 2, Faraday.default_connection.options.open_timeout
  end

  test "explicit timeout overrides the default" do
    conn = Faraday.new(url: 'https://example.com') do |f|
      f.options.timeout = 0.5
      f.adapter Faraday.default_adapter
    end
    assert_equal 0.5, conn.options.timeout
  end

  test "sets default User-Agent header for Faraday connections" do
    # Create a new Faraday connection without any custom headers
    conn = Faraday.new(url: 'https://example.com')
    
    # Check that the default User-Agent is set
    assert_equal 'packages.ecosyste.ms', conn.headers['User-Agent']
  end

  test "allows overriding default User-Agent header" do
    # Create a connection with custom User-Agent
    conn = Faraday.new(url: 'https://example.com') do |f|
      f.headers['User-Agent'] = 'custom-agent'
    end
    
    # Check that the custom User-Agent is used
    assert_equal 'custom-agent', conn.headers['User-Agent']
  end

  test "default User-Agent is applied to direct Faraday.get calls" do
    # Stub the request to check headers
    stub_request(:get, "https://example.com/test")
      .to_return(status: 200, body: "success")
    
    # Make a direct Faraday.get call
    response = Faraday.get('https://example.com/test')
    
    # Verify the request was made with the correct User-Agent
    assert_requested :get, "https://example.com/test",
      headers: { 'User-Agent' => 'packages.ecosyste.ms' }
  end

  test "registry quota readings use the host's header format and preserve zero" do
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_rate_limit_remaining' }
    {
      'api.github.com' => [{'X-RateLimit-Remaining' => '0'}, 0],
      'hex.pm' => [{'x-ratelimit-remaining' => '99'}, 99],
      'huggingface.co' => [{'RateLimit' => '"api";r=499;t=292'}, 499],
      'salsa.debian.org' => [{'RateLimit-Limit' => '60', 'RateLimit-Remaining' => '3599'}, 3599]
    }.each do |host, (headers, remaining)|
      url = "https://#{host}/example"
      stub_request(:get, url).to_return(headers: headers)
      Appsignal.expects(:add_distribution_value).with('registry_rate_limit_remaining', remaining, host: host)
      Faraday.get(url)
    end
  end

  test "unknown hosts and malformed quota headers do not generate quota metrics" do
    Appsignal.stubs(:add_distribution_value).with { |name, *| name != 'registry_rate_limit_remaining' }
    Appsignal.expects(:add_distribution_value).with('registry_rate_limit_remaining', anything, anything).never
    stub_request(:get, 'https://example.org/x').to_return(headers: {'X-RateLimit-Remaining' => '90'})
    stub_request(:get, 'https://hex.pm/x').to_return(headers: {'X-RateLimit-Remaining' => 'bad'})
    Faraday.get('https://example.org/x')
    Faraday.get('https://hex.pm/x')
  end

  test "Faraday.get emits registry_http_requests metric" do
    stub_request(:get, "https://direct.example.org/x").to_return(status: 200)
    Appsignal.expects(:increment_counter).with("registry_http_requests", 1, host: "direct.example.org", status: "200")
    Appsignal.stubs(:add_distribution_value)
    Faraday.get("https://direct.example.org/x")
  end

  test "Faraday.head emits registry_http_requests metric" do
    stub_request(:head, "https://direct.example.org/x").to_return(status: 404)
    Appsignal.expects(:increment_counter).with("registry_http_requests", 1, host: "direct.example.org", status: "404")
    Appsignal.stubs(:add_distribution_value)
    Faraday.head("https://direct.example.org/x")
  end

  test "default User-Agent is applied to direct Faraday.post calls" do
    # Stub the request to check headers
    stub_request(:post, "https://example.com/test")
      .with(body: "test data")
      .to_return(status: 200, body: "success")
    
    # Make a direct Faraday.post call
    response = Faraday.post('https://example.com/test', 'test data')
    
    # Verify the request was made with the correct User-Agent
    assert_requested :post, "https://example.com/test",
      headers: { 'User-Agent' => 'packages.ecosyste.ms' },
      body: "test data"
  end
end
