require "json"
require "pg"
require "faraday"
require "zlib"

module Dependents
  class Backfill
    TABLES = %w[registries packages versions dependencies].freeze
    BATCH_LIMITS = { "registries" => 5000, "packages" => 1000, "versions" => 5000 }.freeze
    MAX_BATCH_BYTES = 128 * 1024 * 1024

    def initialize(source, destination, slot:, checkpoint:, batch_size: 50_000)
      @source = source
      @destination = destination
      @slot = slot
      @checkpoint = checkpoint
      @batch_size = Integer(batch_size)
      raise ArgumentError, "invalid batch size" unless @batch_size.between?(1, 50_000)
    end

    def run(max_batches: nil, delay: 0, through: TABLES.last)
      raise ArgumentError, "unknown backfill table" unless TABLES.include?(through)

      File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
        raise "backfill already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        identity = verify
        @columns = TABLES.to_h { |table| [table, columns(table)] }
        state = File.exist?(@checkpoint) ? JSON.parse(File.read(@checkpoint)) : start(identity)
        raise "source or mirror changed" unless state.fetch("identity") == identity

        batches = 0
        TABLES.each do |table|
          range = state.fetch("tables").fetch(table)
          while range.fetch("after") < range.fetch("upper")
            return if max_batches && batches >= max_batches
            if batches.positive? && (batches % 100).zero?
              raise "source or mirror changed" unless verify == identity
            end
            size = [@batch_size, BATCH_LIMITS.fetch(table, @batch_size)].min
            high = [range["after"] + size, range["upper"]].min
            high, rows = copy(table, range["after"], high)
            range["after"] = high
            range["rows"] += rows
            save(state)
            puts "#{table} through #{high}/#{range['upper']} (#{range['rows']} rows)"
            batches += 1
            sleep delay if delay.positive?
          end
          break if table == through
        end
        raise "source or mirror changed" unless verify == identity
      end
    end

    def verify
      slot = @source.exec_params(<<~SQL, [@slot]).first
        SELECT database, slot_name FROM pg_replication_slots
        WHERE slot_name = $1 AND database = current_database() AND active
          AND plugin = 'pgoutput' AND wal_status IN ('reserved', 'extended')
      SQL
      raise "replication slot unavailable" unless slot

      tables = JSON.parse(post(<<~SQL)).fetch("data")
        SELECT name, uuid FROM system.tables WHERE database = currentDatabase()
          AND engine = 'ReplacingMergeTree' AND sorting_key IN ('id', '(id)')
          AND partition_key = ''
          AND (startsWith(engine_full, 'ReplacingMergeTree(_peerdb_version, _peerdb_is_deleted)')
               OR startsWith(engine_full, 'ReplacingMergeTree(_peerdb_version)'))
          AND engine_full NOT LIKE '%enable_replacing_merge_with_cleanup_for_min_age_to_force_merge = 1%'
        ORDER BY name FORMAT JSON
      SQL
      ids = tables.to_h { |table| [table.fetch("name"), table.fetch("uuid")] }
      missing = TABLES - ids.keys
      raise "missing or incompatible mirror tables: #{missing.join(', ')}" if missing.any?
      { "slot" => slot, "tables" => TABLES.to_h { |name| [name, ids.fetch(name)] } }
    end

    def start(identity)
      tables = TABLES.to_h do |table|
        upper = @source.exec("SELECT max(id) FROM public.#{table}").getvalue(0, 0)
        [table, { "upper" => upper.to_i, "after" => 0, "rows" => 0 }]
      end
      state = { "identity" => identity, "tables" => tables }
      save(state)
      state
    end

    def save(state)
      File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
      File.rename("#{@checkpoint}.tmp", @checkpoint)
    end

    def columns(table)
      types = @source.exec_params(<<~SQL, [table]).to_h { |row| row.values }
        SELECT column_name, data_type FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = $1 ORDER BY ordinal_position
      SQL
      fields = JSON.parse(post(<<~SQL)).fetch("data")
        SELECT name, type FROM system.columns WHERE database = currentDatabase()
          AND table = '#{table}' AND name NOT IN ('_peerdb_version', '_peerdb_is_deleted', '_peerdb_synced_at')
        ORDER BY position FORMAT JSON
      SQL
      raise "column mismatch for #{table}" if types.empty? || fields.map { |field| field.fetch("name") }.sort != types.keys.sort
      fields.to_h do |field|
        name = field.fetch("name")
        raise "unexpected column" unless name.match?(/\A[a-z_][a-z_0-9]*\z/)
        quoted = PG::Connection.quote_ident(name)
        expression = case types.fetch(name)
                     when "json", "jsonb" then "#{quoted}::text"
                     when "ARRAY" then "COALESCE(#{quoted}, '{}')"
                     else quoted
                     end
        [quoted, expression]
      end
    end

    def copy(table, low, high)
      columns = @columns.fetch(table)
      loop do
        data, rows = read_batch(table, columns, low, high)
        if data
          return [high, 0] if data.empty?

          post("INSERT INTO #{table} (#{columns.keys.join(", ")}, _peerdb_version, _peerdb_is_deleted) FORMAT JSONCompactEachRow", data)
          return [high, rows]
        end

        raise "#{table} id #{high} exceeds the batch byte limit" if high == low + 1
        high = low + (high - low) / 2
      end
    end

    def read_batch(table, columns, low, high)
      # JSON escapes control characters, so CSV can pass each JSON array through unchanged.
      sql = <<~SQL
        COPY (SELECT json_build_array(#{columns.values.join(", ")}, 0, 0) FROM public.#{table}
          WHERE id > #{low} AND id <= #{high} ORDER BY id)
        TO STDOUT WITH (FORMAT CSV, QUOTE E'\x01', DELIMITER E'\x02')
      SQL
      data = String.new(encoding: Encoding::BINARY)
      result = @source.copy_data(sql) do
        while (line = @source.get_copy_data)
          # Drain COPY before retrying a smaller range on the same connection.
          next unless data
          if data.bytesize + line.bytesize > MAX_BATCH_BYTES
            data = nil
          else
            data << line
          end
        end
      end
      [data, result.cmd_tuples]
    end

    def post(sql, data = nil)
      response = @destination.post do |request|
        if data
          request.params["query"] = sql
          request.params["date_time_input_format"] = "best_effort"
          request.params["input_format_null_as_default"] = 0
          request.params["async_insert"] = 0
          request.headers["Content-Encoding"] = "gzip"
          request.body = Zlib.gzip(data, level: 1)
        else
          request.body = sql
        end
        request.params["wait_end_of_query"] = 1
      end
      raise "ClickHouse HTTP #{response.status}" unless response.success?
      response.body
    end
  end
end
