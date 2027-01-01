require "net/http"
require "tempfile"

class RegistryRankingPublisher
  include ReplicationCheck

  LOCK_TTL = 15.minutes.to_i
  BATCH_SIZE = 1_000
  STRUCTURE = "id Int64, revision UInt32, active UInt8, eligible UInt8, downloads Nullable(Int64), " \
              "dependent_repos_count Nullable(Int64), dependent_packages_count Nullable(Int64), docker_downloads_count Nullable(Int64)"

  attr_reader :report

  def initialize(registry)
    @registry = registry
  end

  def run(apply: false)
    raise "empty registry" unless @registry.packages_count.positive?

    Package.connection_pool.with_connection do |connection|
      @connection = connection
      locked = acquire_lock! if apply
      @report = { registry: @registry.name, mode: apply ? "apply" : "dry_run", packages: 0, changes: 0,
                  promotions: 0, demotions: 0, conflicts: 0, written: 0, retries: 0, through_id: nil }
      Tempfile.create("ranking-inputs") do |input|
        Tempfile.create("ranking-results") do |output|
          export(input)
          prepare(input, output)
          Package.uncached { publish(output, apply) }
        end
      end
      @report
    ensure
      release_lock if locked
      @token = nil
    end
  end

  # Older publishers take an exclusive lock with a signed 32-bit registry ID.
  def legacy_lock_available
    return "TRUE" if @registry.id > 2_147_483_647

    "pg_try_advisory_xact_lock_shared(hashtext('registry_rankings'), #{@registry.id.to_i})"
  end

  def acquire_lock!
    @token = SecureRandom.uuid
    acquired = @connection.exec_update(<<~SQL, "Acquire ranking lease", [@registry.id, @token])
      INSERT INTO registry_ranking_leases (registry_id, token, expires_at)
      SELECT $1::bigint, $2::uuid, clock_timestamp() + interval '#{LOCK_TTL} seconds'
      WHERE #{legacy_lock_available}
      ON CONFLICT (registry_id) DO UPDATE
      SET token = EXCLUDED.token, expires_at = clock_timestamp() + interval '#{LOCK_TTL} seconds'
      WHERE registry_ranking_leases.expires_at <= clock_timestamp()
    SQL
    raise "ranking import already running" unless acquired == 1

    @renew_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
    true
  end

  def release_lock
    @connection.exec_delete("DELETE FROM registry_ranking_leases WHERE registry_id = $1 AND token = $2",
      "Release ranking lease", [@registry.id, @token])
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.warn("Could not release ranking lease for registry #{@registry.id} (#{error.class}), leaving it to expire")
  end

  def renew_lock!(connection = @connection)
    renewed = connection.exec_update(<<~SQL, "Renew ranking lease", [@registry.id, @token])
      UPDATE registry_ranking_leases SET expires_at = clock_timestamp() + interval '#{LOCK_TTL} seconds'
      WHERE registry_id = $1::bigint AND token = $2 AND expires_at > clock_timestamp()
        AND #{legacy_lock_available}
    SQL
    raise "ranking import lock lost" unless renewed == 1
    @renew_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
  end

  def refresh_lock_if_due(copying: false)
    return unless @token && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @renew_at
    return renew_lock! unless copying

    # PostgreSQL cannot execute another statement on the COPY connection.
    raise "ranking export needs a second PostgreSQL connection to renew its lease" if Package.connection_pool.size < 2
    connection = Package.connection_pool.checkout
    renew_lock!(connection)
  ensure
    Package.connection_pool.checkin(connection) if connection
  end

  def export(file)
    # xmin lets a concurrent change invalidate just that package's result.
    sql = <<~SQL
      COPY (
        SELECT id, xmin, coalesce(status = 'active', false)::int,
               coalesce(status NOT IN ('removed','unpublished'), false)::int,
               downloads, dependent_repos_count, dependent_packages_count, docker_downloads_count
        FROM packages WHERE registry_id = #{@registry.id.to_i} ORDER BY id
      ) TO STDOUT
    SQL
    pg = @connection.raw_connection
    pg.copy_data(sql) do
      while (row = pg.get_copy_data)
        file.write(row)
        refresh_lock_if_due(copying: true)
      end
    end
    raise "empty ranking input" if file.size.zero?
    file.rewind
  end

  def prepare(input, output)
    calculate(input, output)
    missing = validate(input, output)
    return if missing.empty?

    # Reuse the export so new packages cannot move the cutoff while the dictionary catches up.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15.minutes.to_i
    30.times do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break unless remaining.positive?
      sleep([30, remaining].min)
      renew_lock! if @token
      status = ClickhouseDependents.query(<<~SQL, ids: missing.to_json).fetch(0)
        SELECT arrayAll(id -> dictHas('repository_stats', id), {ids:Array(UInt64)}) AS ready
      SQL
      next unless status["ready"] == 1

      input.rewind
      output.rewind
      output.truncate(0)
      calculate(input, output)
      missing = validate(input, output)
      return if missing.empty?
    end
    raise "missing repository statistics"
  end

  def ranking_sql
    Rails.root.join("lib/clickhouse/registry_rankings.sql").read
  end

  def calculate(input, output)
    renew_lock! if @token
    check_stats!
    uri = URI(ENV.fetch("CLICKHOUSE_URL"))
    uri.query = URI.encode_www_form(readonly: 2, query: ranking_sql,
                                   param_packages: @registry.packages_count, param_hackage: @registry.ecosystem == "hackage" ? 1 : 0)
    request = Net::HTTP::Post.new(uri)
    request.basic_auth(ENV.fetch("CLICKHOUSE_USER"), ENV.fetch("CLICKHOUSE_PASSWORD"))
    request["X-ClickHouse-Database"] = ENV.fetch("CLICKHOUSE_DATABASE")
    request.set_form([["ranking_inputs_structure", STRUCTURE], ["ranking_inputs_format", "TSV"],
                      ["ranking_inputs", input, { filename: "packages.tsv" }]], "multipart/form-data")
    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 300) do |http|
      http.request(request) do |response|
        response.value
        response.response_byte_limit = BoundedArchive::MAX_STREAM_BYTES
        response.read_body do |chunk|
          output.write(chunk)
          refresh_lock_if_due
        end
      end
    end
    check_stats!
  end

  def check_stats!
    row = ClickhouseDependents.query(<<~SQL).fetch(0)
      SELECT toUInt8(loaded_at >= now() - INTERVAL 15 MINUTE AND
        (SELECT fromUnixTimestamp64Nano(max(version)) FROM repository_counts) >= now() - INTERVAL 15 MINUTE) AS fresh
      FROM repository_stats_health
    SQL
    raise "stale repository statistics" unless row["fresh"] == 1
  end

  def validate(input, output)
    input.rewind
    output.rewind
    @report[:packages] = 0
    @report[:critical_threshold_unreachable] = false
    missing = []
    output.each_line do |line|
      key = input.gets&.split("\t", 3)&.first(2)
      raise "unexpected ranking row" unless key && line.start_with?("#{key.join("\t")}\t{") && line.match?(/\}\t(?:[01]|\\N)\t[01]\t[01]\n\z/)
      @report[:critical_threshold_unreachable] ||= line.end_with?("\t1\t0\n", "\t1\t1\n")
      missing << Integer(key.first) if missing.size < 100 && line.end_with?("\t1\n")
      @report[:packages] += 1
      refresh_lock_if_due
    end
    raise "incomplete ranking results" unless input.eof?
    missing
  end

  def publish(output, apply)
    output.rewind
    output.each_line.each_slice(BATCH_SIZE) do |lines|
      batch = lines.join.chomp
      result = apply ? write(batch) : compare(batch)
      @report[:through_id] = lines.last.to_i
      @report[:conflicts] += lines.size - result["matched"] + result["changed"] - result["affected"]
      @report[:changes] += result["changed"]
      @report[:promotions] += result["promotions"]
      @report[:demotions] += result["demotions"]
      next unless apply

      @report[:written] += result["affected"]
      sleep(result["affected"].fdiv(150)) if result["affected"].positive?
    end
  end

  def compare(batch, apply: false)
    update = <<~SQL if apply
      , written AS (
        UPDATE packages p
        SET rankings = (CASE WHEN jsonb_typeof(p.rankings::jsonb) = 'object' THEN p.rankings::jsonb ELSE '{}' END || c.scores)::json,
            critical = CASE WHEN c.flag OR (c.flag IS FALSE AND p.critical) THEN c.flag ELSE p.critical END,
            updated_at = statement_timestamp()
        FROM changes c WHERE p.id = c.id AND p.xmin = c.revision
        RETURNING p.id
      )
    SQL
    # A transaction pool can assign a different PostgreSQL session to each statement.
    @connection.select_one(<<~SQL, "Registry rankings", [batch])
      WITH batch AS MATERIALIZED (
        SELECT fields[1]::bigint AS id, fields[2]::xid AS revision,
               fields[3]::jsonb AS scores, fields[4]::boolean AS flag
        FROM (
          SELECT string_to_array(line, chr(9), '\\N') AS fields
          FROM string_to_table($1, chr(10)) AS rows(line)
        ) parsed
      ), matched AS MATERIALIZED (
        SELECT d.*, coalesce(p.critical, false) AS was_critical, p.rankings::jsonb AS rankings,
               -- Spread registry-wide drift across runs using 50% to 100% of the tolerance.
               0.5 + (d.id % 1001) * 0.0005 AS tolerance_factor
        FROM packages p JOIN batch d
          ON p.id = d.id AND p.xmin = d.revision
        WHERE p.registry_id = #{@registry.id.to_i}
      ), changes AS (
        SELECT * FROM matched
        WHERE flag <> was_critical OR CASE WHEN rankings @> scores THEN false ELSE EXISTS (
          SELECT 1 FROM jsonb_each(scores) metric
          CROSS JOIN LATERAL (VALUES (rankings -> metric.key, metric.value)) AS score(stored, proposed)
          WHERE CASE WHEN jsonb_typeof(stored) = 'number' AND jsonb_typeof(proposed) = 'number' THEN
            abs(stored::numeric - proposed::numeric) > least(0.05, stored::numeric * 0.001) * tolerance_factor
            OR (metric.key = 'average' AND floor(stored::numeric) <> floor(proposed::numeric))
            -- Badge labels use Ruby Float#round(1), which scales before rounding.
            OR (least(stored::float8, proposed::float8) < 10.05
                AND floor(stored::float8 * 10 + 0.5) <> floor(proposed::float8 * 10 + 0.5))
          ELSE stored IS DISTINCT FROM proposed END
        ) END
      )
      #{update}
      SELECT (SELECT count(*) FROM matched) AS matched, count(*) AS changed,
             count(*) FILTER (WHERE flag AND NOT was_critical) AS promotions,
             count(*) FILTER (WHERE NOT flag AND was_critical) AS demotions,
             (SELECT count(*) FROM #{apply ? 'written' : 'changes'}) AS affected
      FROM changes
    SQL
  end

  def write(batch)
    delays = [1, 2]
    begin
      check_replication!
      write_batch(batch)
    rescue ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked, ActiveRecord::QueryCanceled, ReplicationCheck::UnhealthySlot => error
      raise if error.is_a?(ActiveRecord::QueryCanceled) && !error.message.include?("statement timeout")
      delay = delays.shift
      raise unless delay

      @report[:retries] += 1
      sleep(delay)
      retry
    end
  end

  def write_batch(batch)
    Package.transaction(requires_new: true) do
      @connection.execute("SET LOCAL lock_timeout = '1s'")
      @connection.execute("SET LOCAL statement_timeout = '15s'")
      # Hold the lease row until the package updates commit.
      renew_lock!
      compare(batch, apply: true)
    end
  end
end
