require 'net/http'

module RemoteResponseLimit
  class Exceeded < Faraday::Error; end

  MAX_BYTES = 256.megabytes

  # Net::HTTP delivers decoded chunks to this destination before buffering them.
  module NetHttp
    attr_writer :response_byte_limit

    def read_body_0(destination)
      remaining = @response_byte_limit || RemoteResponseLimit::MAX_BYTES
      super(Net::ReadAdapter.new(proc do |chunk|
        remaining -= chunk.bytesize
        raise Exceeded, 'HTTP response exceeds byte limit' if remaining.negative?

        destination << chunk
      end))
    end
  end
end

Net::HTTPResponse.prepend(RemoteResponseLimit::NetHttp)

require 'ethon'

module RemoteResponseLimit
  # libcurl decodes the body before Ethon buffers it or runs streaming callbacks.
  module Curl
    def reset_transfer_state
      @remaining_bytes = RemoteResponseLimit::MAX_BYTES
      super
    end

    def body(chunk)
      @remaining_bytes -= chunk.bytesize
      return :abort if @remaining_bytes.negative?

      super
    end
  end
end

Ethon::Easy.prepend(RemoteResponseLimit::Curl)
