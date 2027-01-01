require 'faraday/typhoeus'
require_relative '../../lib/registry_metrics'
Faraday.default_adapter = :typhoeus

Faraday.default_connection_options = {
  headers: {
    'User-Agent' => 'packages.ecosyste.ms'
  },
  request: {
    timeout: 5,
    open_timeout: 2
  }
}

Faraday.default_connection = Faraday.new do |builder|
  builder.request :instrumentation
  builder.adapter Faraday.default_adapter
end

ActiveSupport::Notifications.subscribe("request.faraday") do |*args|
  event = ActiveSupport::Notifications::Event.new(*args)
  env = event.payload
  host = env[:url].host
  status = env[:status] || 0
  Appsignal.increment_counter("registry_http_requests", 1, host: host, status: status.to_s)
  Appsignal.add_distribution_value("registry_http_duration", event.duration, host: host)
  RegistryMetrics.quota(host, env[:response_headers])
rescue => e
  Rails.logger.warn("request.faraday subscriber error: #{e.class} #{e.message}")
end
