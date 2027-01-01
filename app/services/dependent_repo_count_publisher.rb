require "tempfile"

class DependentRepoCountPublisher
  include DependentCountWrites

  LOCK_TTL = 15.minutes.to_i
  LAST_ECOSYSTEMS = "dependent-repo-counts:last-ecosystems"

  def initialize(ecosystem = nil)
    @ecosystem = ecosystem&.downcase
  end

  def run_all(apply: nil)
    generation = serving_uuid
    raise "unexpected serving UUID" if apply && apply != generation

    sql = <<~SQL
      SELECT ecosystem, count(), sum(n) FROM (
        SELECT ecosystem, package_name, count() AS n FROM dependent_repositories
        GROUP BY ecosystem, package_name
      ) GROUP BY ecosystem ORDER BY ecosystem FORMAT JSONCompactEachRow
    SQL
    sources = connection.post("", sql).body.each_line.to_h do |line|
      ecosystem, names, relationships = JSON.parse(line)
      [ecosystem, { names: Integer(names), relationships: Integer(relationships) }]
    end
    raise "empty dependent counts" if sources.empty?
    raise "serving table changed" unless serving_uuid == generation

    catalog = Registry.distinct.pluck("LOWER(ecosystem)").compact.sort
    previous = JSON.parse(REDIS.get(LAST_ECOSYSTEMS) || "[]")
    results = (sources.keys & catalog).to_h do |ecosystem|
      result = self.class.new(ecosystem).run(apply: apply)
      raise "serving table changed" unless result[:serving_uuid] == generation
      [ecosystem, result]
    end
    raise "serving table changed" unless serving_uuid == generation
    REDIS.set(LAST_ECOSYSTEMS, sources.keys.to_json) if apply
    { mode: apply ? "apply" : "dry_run", serving_uuid: generation, new_ecosystems: sources.keys - previous,
      without_registry: sources.except(*catalog), without_observations: catalog - sources.keys, results: results }
  end

  def run(apply: nil)
    return run_all(apply: apply) if @ecosystem.nil?

    @registries = Registry.where("lower(ecosystem) = ?", @ecosystem).order(:id).index_by(&:id)
    raise "no registry for #{@ecosystem}" if @registries.empty?

    @sources = @registries.transform_values(&:dependent_repo_source)
    return reconcile(nil) unless apply

    key = "dependent-repo-counts:ecosystem:#{@ecosystem}"
    token = SecureRandom.uuid
    raise "import already running for #{@ecosystem}" unless REDIS.set(key, token, nx: true, ex: LOCK_TTL)

    begin
      reconcile(apply) do
        renewed = REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('expire', KEYS[1], ARGV[2]) end return 0",
          keys: [key], argv: [token, LOCK_TTL])
        raise "import lock lost for #{@ecosystem}" unless renewed == 1
      end
    ensure
      REDIS.eval("if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) end return 0",
        keys: [key], argv: [token])
    end
  end

  def reconcile(apply, &before_write)
    generation = serving_uuid
    raise "unexpected serving UUID" if apply && apply != generation

    report = { mode: apply ? "apply" : "dry_run", ecosystem: @ecosystem, registries: @registries.values.map(&:name), serving_uuid: generation,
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
      http.adapter StreamingNetHttp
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
    packages = Package.where(registry_id: @registries.keys, name: names)
                      .pluck(:id, :registry_id, :name, :dependent_repos_count, :critical)
                      .group_by { |_, _, name| name }
    stats[:unmatched_names] += counts.size - packages.size
    stats[:names] += counts.size
    stats[:relationships] += counts.values.sum
    changes = []
    packages.each do |name, rows|
      if rows.size > 1 && rows.map { |_, registry_id| @sources.fetch(registry_id) }.uniq.size > 1
        stats[:ambiguous_names] += 1
        stats[:ambiguous_relationships] += counts.fetch(name)
        next
      end

      value = counts.fetch(name)
      stats[:matched_names] += 1
      stats[:matched_relationships] += value
      rows.each do |id, registry_id, _, old, critical|
        stats[:matched] += 1
        next if old == value

        stats[value < old.to_i ? :decreases : :increases] += 1
        stats[:from_zero] += 1 if old.to_i.zero?
        stats[:critical_changes] += 1 if critical
        changes << [id, registry_id, name, old, value]
      end
    end
    changes
  end

  def publish(batch)
    connection = Package.connection
    values = batch.map do |id, registry_id, name, old, value|
      "(#{id}, #{registry_id}, #{connection.quote(name)}, #{connection.quote(old)}::integer, #{value})"
    end
    connection.update(<<~SQL)
      UPDATE packages AS p SET dependent_repos_count = c.new_count, updated_at = statement_timestamp()
      FROM (VALUES #{values.join(",")}) AS c(id, registry_id, name, old_count, new_count)
      WHERE p.id = c.id AND p.registry_id = c.registry_id AND p.name = c.name
        AND p.dependent_repos_count IS NOT DISTINCT FROM c.old_count
    SQL
  end
end
