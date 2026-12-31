module EcosystemsApiClient
  extend ActiveSupport::Concern

  class RequestError < StandardError
    attr_reader :method, :status, :url

    def initialize(url, status, method: 'GET')
      @url = url
      @status = status
      @method = method
      super("#{method} #{url} returned HTTP #{status}")
    end
  end

  class ServerError < RequestError; end

  class_methods do
    def ecosystems_api_get(url, options = {})
      response = Faraday.get(url) do |req|
        req.headers['User-Agent'] = 'packages.ecosyste.ms'
        req.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
        req.headers.merge!(options[:headers] || {})
        req.params = options[:params] if options[:params]
      end
      return response.status if options[:status_only]
      yield response if block_given?
      
      unless response.success?
        raise (response.status >= 500 ? ServerError : RequestError).new(url, response.status) if options[:raise_on_error]
        return nil
      end
      
      if options[:raw]
        response.body
      else
        JSON.parse(response.body)
      end
    rescue JSON::ParserError, Faraday::Error
      raise if options[:raise_on_error]
      nil
    end

    def ecosystems_api_post(url, body = nil, options = {})
      response = Faraday.post(url) do |req|
        req.headers['User-Agent'] = 'packages.ecosyste.ms'
        req.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
        req.headers['Content-Type'] = 'application/json'
        req.headers.merge!(options[:headers] || {})
        req.body = body.to_json if body
      end
      
      return nil unless response.success?
      
      if options[:raw]
        response.body
      else
        JSON.parse(response.body)
      end
    rescue JSON::ParserError, Faraday::Error
      nil
    end
  end

  def ecosystems_api_get(url, options = {}, &block)
    self.class.ecosystems_api_get(url, options, &block)
  end

  def ecosystems_api_post(url, body = nil, options = {})
    self.class.ecosystems_api_post(url, body, options)
  end
end
