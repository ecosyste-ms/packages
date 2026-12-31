class RepositoryPingCooldown
  RESERVATION = 1.minute
  COOLDOWN = 15.minutes

  def self.key(url)
    "packages:#{Rails.env}:ping:#{Digest::SHA256.hexdigest(url.downcase)}"
  end

  def self.run(url)
    key = self.key(url)
    token = SecureRandom.uuid
    begin
      acquired = REDIS.set(key, token, nx: true, ex: RESERVATION.to_i)
    rescue Redis::BaseError
      return yield
    end
    return unless acquired

    status = yield
  ensure
    finish(key, token, status) if acquired
  end

  def self.finish(key, token, status)
    ttl = case status
          when 200..299 then COOLDOWN
          when 404, 429 then RESERVATION
          else 0
          end
    REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('expire', KEYS[1], ARGV[2]) end return 0",
      keys: [key], argv: [token, ttl.to_i])
  rescue Redis::BaseError
    nil
  end
end
