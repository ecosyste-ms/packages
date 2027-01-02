class PackageSearchCache
  def initialize(term, registry_id, filters)
    @digest = Digest::SHA256.hexdigest([term, registry_id, filters].to_json)
  end

  def fetch(*parts)
    key = ["package-search", @digest, *parts].join(":")
    cache = Rails.cache
    value = cache.read(key)
    return value if value

    lock = "#{key}:running"
    acquired = cache.write(lock, true, unless_exist: true, expires_in: 8.seconds)
    return yield if acquired.nil?

    if acquired == false
      # read_multi bypasses the request-local cached miss while another worker fills the entry.
      5.times do
        sleep 0.05
        value = cache.read_multi(key)[key]
        return value if value
      end
      raise ClickhouseReader::Busy
    end

    begin
      # Another request may have finished between the initial read and the lock.
      value = cache.read_multi(key)[key]
      return value if value

      value = yield
      cache.write(key, value, expires_in: 1.minute)
      value
    ensure
      cache.delete(lock)
    end
  end
end
