require 'timeout'
require 'faraday/retry'

class RegistryDownload
  class Failed < StandardError; end

  class AttemptDeadline < Faraday::Middleware
    def call(env)
      Timeout.timeout(options.fetch(:seconds), Faraday::TimeoutError) { @app.call(env) }
    end
  end

  def self.fetch(url, path, deadline: 600)
    uri = URI.parse(url)
    raise Failed, 'Expected an HTTP URL' unless uri.is_a?(URI::HTTP) && uri.host

    File.open(path, 'wb') do |file|
      connection = Faraday.new do |builder|
        builder.options.open_timeout = 10
        builder.options.timeout = 120
        builder.headers['Accept-Encoding'] = 'identity'
        builder.request :retry, max: 2, interval: 1, backoff_factor: 2, max_interval: 120,
          exceptions: [Faraday::TimeoutError, Faraday::ConnectionFailed, Faraday::RetriableResponse],
          retry_statuses: [408, 429, 500, 502, 503, 504],
          retry_block: proc { file.reopen(path, 'wb') }
        builder.use AttemptDeadline, seconds: deadline
        builder.use Faraday::FollowRedirects::Middleware, limit: 5
        builder.request :instrumentation
        builder.adapter StreamingNetHttp
      end

      response = connection.get(uri) do |request|
        request.options.on_data = proc do |chunk, _, env|
          file.write(chunk) if env.status == 200
        end
      end
      raise Failed, "HTTP #{response.status}" unless response.status == 200
      raise Failed, 'Empty download' if file.pos.zero?
    end
  end
end
