class RepositoryPingCooldown
  def self.key(url)
    "packages:#{Rails.env}:ping:#{Digest::SHA256.hexdigest(url.downcase)}"
  end

  def self.run(url)
    key = self.key(url)
    token = SecureRandom.uuid
    begin
      acquired = REDIS.set(key, token, nx: true, ex: 15.minutes.to_i)
    rescue Redis::BaseError
      return yield
    end
    return unless acquired

    result = yield
  ensure
    release(key, token) if acquired && !result
  end

  def self.release(key, token)
    REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) end return 0",
      keys: [key], argv: [token])
  rescue Redis::BaseError
    nil
  end
end
