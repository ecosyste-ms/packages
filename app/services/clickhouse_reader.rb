class ClickhouseReader
  class Unavailable < RuntimeError; end

  def self.timestamp(value)
    return unless value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|\+00:00)?)?\z/)

    DateTime.iso8601(value.tr(" ", "T")).strftime("%F %T.%6N")
  rescue Date::Error
    nil
  end

  def self.query(sql, params = {})
    connection = Faraday.new(url: ENV.fetch("CLICKHOUSE_URL")) do |http|
      http.request :authorization, :basic, ENV.fetch("CLICKHOUSE_USER"), ENV.fetch("CLICKHOUSE_PASSWORD")
      http.options.open_timeout = 2
      http.options.timeout = 5
    end
    response = connection.post do |request|
      request.headers["X-ClickHouse-Database"] = ENV.fetch("CLICKHOUSE_DATABASE")
      request.params["readonly"] = 1
      params.each { |key, value| request.params["param_#{key}"] = value }
      request.body = "#{sql} FORMAT JSON"
    end
    raise Unavailable, "ClickHouse returned HTTP #{response.status}" unless response.success?

    JSON.parse(response.body).fetch("data")
  rescue Faraday::Error, JSON::ParserError, KeyError => error
    raise Unavailable, error.class.name
  end
end
