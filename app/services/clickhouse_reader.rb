class ClickhouseReader
  class Unavailable < RuntimeError; end
  class Busy < Unavailable; end

  def self.timestamp(value)
    return unless value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|\+00:00)?)?\z/)

    DateTime.iso8601(value.tr(" ", "T")).strftime("%F %T.%6N")
  rescue Date::Error
    nil
  end

  def self.config_prefix
    "CLICKHOUSE"
  end

  def self.query(sql, params = {})
    user = ENV.fetch("#{config_prefix}_USER")
    password = ENV.fetch("#{config_prefix}_PASSWORD")
    database = ENV.fetch("#{config_prefix}_DATABASE")
    raise Unavailable, "Missing ClickHouse user or database" if user.blank? || database.blank?

    connection = Faraday.new(url: ENV.fetch("CLICKHOUSE_URL")) do |http|
      http.request :authorization, :basic, user, password
      http.options.open_timeout = 2
      http.options.timeout = 5
    end
    response = connection.post do |request|
      request.headers["X-ClickHouse-Database"] = database
      request.params["readonly"] = 1
      params.each { |key, value| request.params["param_#{key}"] = value }
      request.body = "#{sql} FORMAT JSON"
    end
    unless response.success?
      code = response.headers["X-ClickHouse-Exception-Code"] || response.body.to_s[/\ACode: (\d+)\./, 1]
      raise Busy if code == "202"

      raise Unavailable, "ClickHouse returned HTTP #{response.status}"
    end

    JSON.parse(response.body).fetch("data")
  rescue Faraday::Error, JSON::ParserError, KeyError => error
    raise Unavailable, error.class.name
  end
end
