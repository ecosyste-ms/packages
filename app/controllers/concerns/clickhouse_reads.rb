module ClickhouseReads
  def with_clickhouse_headers(enabled)
    @clickhouse_enabled = enabled
    override = %w[true false].include?(params[:clickhouse])
    response.headers["X-Source"] = "postgresql" if override || enabled
    yield
  ensure
    response.cache_control.replace(no_store: true) if override
  end

  def clickhouse_result
    return unless @clickhouse_enabled

    result = yield
    response.headers["X-Source"] = "clickhouse" if result
    result
  rescue ClickhouseReader::Unavailable => error
    Rails.logger.warn("ClickHouse #{controller_name}##{action_name} unavailable: #{error.message}")
    nil
  end

  def clickhouse_enabled?(setting, registry_name)
    return true if params[:clickhouse] == "true"
    return false if params[:clickhouse] == "false"

    ENV.fetch(setting, "").split(",").any? do |entry|
      entry.strip == "*" || entry.strip.casecmp?(registry_name)
    end
  end
end
