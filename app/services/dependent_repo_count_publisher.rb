require "tempfile"

class DependentRepoCountPublisher
  include DependentCountWrites

  LOCK_TTL = 15.minutes.to_i
  REGISTRIES = { "cargo" => "crates.io", "npm" => "npmjs.org", "pypi" => "pypi.org", "rubygems" => "rubygems.org" }.freeze

  def initialize(ecosystem)
    @ecosystem = ecosystem.downcase
    @registry = Registry.where("lower(ecosystem) = ?", @ecosystem).find_by!(name: REGISTRIES.fetch(@ecosystem))
  end

  def run(apply: nil)
    return reconcile(nil) unless apply

    key = "dependent-repo-counts:#{@registry.id}"
    token = SecureRandom.uuid
    raise "import already running for #{@registry.name}" unless REDIS.set(key, token, nx: true, ex: LOCK_TTL)

    begin
      reconcile(apply) do
        renewed = REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('expire', KEYS[1], ARGV[2]) end return 0",
          keys: [key], argv: [token, LOCK_TTL])
        raise "import lock lost for #{@registry.name}" unless renewed == 1
      end
    ensure
      REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) end return 0",
        keys: [key], argv: [token])
    end
  end

  def reconcile(apply, &before_write)
    generation = serving_uuid
    raise "unexpected serving UUID" if apply && apply != generation

    report = { mode: apply ? "apply" : "dry_run", registry: @registry.name, serving_uuid: generation,
               written: 0, conflicts: 0, stats: Hash.new(0) }
    Tempfile.create("dependent-repo-counts") do |file|
      download(file)
      raise "serving table changed" unless serving_uuid == generation

      file.rewind
      Package.uncached do
        file.each_line.each_slice(DependentCountPublisher::BATCH_SIZE) do |lines|
          counts = lines.to_h { |line| parse_count(line) }
          changes = compare(counts, report[:stats])
          write_batches(changes, generation, report, &before_write) if apply
        end
      end
    end
    report
  end

  def connection
    @connection ||= Faraday.new(url: ENV.fetch("CLICKHOUSE_URL")) do |http|
      http.request :authorization, :basic, ENV.fetch("REPOS_CLICKHOUSE_USER"), ENV.fetch("REPOS_CLICKHOUSE_PASSWORD")
      http.headers["X-ClickHouse-Database"] = ENV.fetch("REPOS_CLICKHOUSE_DATABASE", "repos")
      http.params["readonly"] = 1
      http.options.open_timeout = 5
      http.options.timeout = 180
      http.response :raise_error
    end
  end

  def serving_uuid
    sql = "SELECT uuid FROM system.tables WHERE database = currentDatabase() AND name = 'dependent_repositories'"
    connection.post("", sql).body.strip.presence || raise("missing serving UUID")
  end

  # Close the ClickHouse request before throttling PostgreSQL writes.
  def download(file)
    counts = <<~SQL
      SELECT package_name, count() FROM dependent_repositories
      WHERE ecosystem = {ecosystem:String}
      GROUP BY ecosystem, package_name
    SQL
    expected = connection.post("", "SELECT count() FROM (#{counts})") do |request|
      request.params["param_ecosystem"] = @ecosystem
    end
    total = Integer(expected.body.strip, 10)
    raise "empty dependent counts" unless total.positive?

    # HTTP chunks can split a UTF-8 character across writes.
    file.binmode
    connection.post do |request|
      request.params["param_ecosystem"] = @ecosystem
      request.options.on_data = proc { |chunk, _| file.write(chunk) }
      request.body = "#{counts} ORDER BY package_name FORMAT JSONCompactEachRow"
    end
    file.rewind
    previous = nil
    file.each_line do |line|
      name, value = parse_count(line)
      raise "invalid package name" unless name.is_a?(String) && !name.empty? && (!previous || previous < name)
      raise "invalid dependent count" unless value.between?(1, 2_147_483_647)
      previous = name
    end
    raise "incomplete dependent counts" unless file.lineno == total
  end

  def parse_count(line)
    name, count = JSON.parse(line)
    [name, Integer(count.to_s, 10)]
  end

  def compare(counts, stats)
    names = counts.keys.reject { |name| name.include?("\0") }
    packages = @registry.packages.where(name: names).pluck(:id, :name, :dependent_repos_count, :critical)
    stats[:unmatched_names] += counts.size - packages.size
    stats[:matched] += packages.size
    packages.filter_map do |id, name, old, critical|
      value = counts.fetch(name)
      next if old == value

      stats[value < old.to_i ? :decreases : :increases] += 1
      stats[:from_zero] += 1 if old.to_i.zero?
      stats[:critical_changes] += 1 if critical
      [id, name, old, value]
    end
  end

  def publish(batch)
    connection = Package.connection
    values = batch.map do |id, name, old, value|
      "(#{id}, #{connection.quote(name)}, #{connection.quote(old)}::integer, #{value})"
    end
    connection.update(<<~SQL)
      UPDATE packages AS p SET dependent_repos_count = c.new_count, updated_at = statement_timestamp()
      FROM (VALUES #{values.join(",")}) AS c(id, name, old_count, new_count)
      WHERE p.id = c.id AND p.registry_id = #{@registry.id} AND p.name = c.name
        AND p.dependent_repos_count IS NOT DISTINCT FROM c.old_count
    SQL
  end
end
