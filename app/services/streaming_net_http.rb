require 'faraday/net_http'

class StreamingNetHttp < Faraday::Adapter::NetHttp
  def save_http_response(env, response)
    if env.stream_response?
      response.response_byte_limit = BoundedArchive::MAX_STREAM_BYTES
      response.ignore_eof = false
    end
    super
  end
end
