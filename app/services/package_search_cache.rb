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

    return wait_for_result(cache, key, lock) unless acquired

    begin
      # Another request may have finished between the initial read and the lock.
      value = cache.read_multi(key)[key]
      return value if value

      value = yield
      cache.write(key, value, expires_in: 1.minute)
      value
    rescue ClickhouseReader::Unavailable => error
      # Only overlapping requests read this signal. A fresh request can retry immediately.
      cache.write("#{key}:failure", error.is_a?(ClickhouseReader::Busy) ? :busy : :unavailable, expires_in: 3.seconds)
      raise
    ensure
      cache.delete(lock)
    end
  end

  def wait_for_result(cache, key, lock)
    # read_multi bypasses the request-local cached miss.
    [0.05, 0.1, 0.2, 0.3, 0.4, 0.45, 0.5].each do |delay|
      sleep delay
      entries = cache.read_multi(key, lock, "#{key}:failure")
      return entries[key] if entries[key]
      next if entries[lock]

      raise ClickhouseReader::Busy if entries["#{key}:failure"] == :busy
      break
    end
    raise ClickhouseReader::Unavailable
  end
end
