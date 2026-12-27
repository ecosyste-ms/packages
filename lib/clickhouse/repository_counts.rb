require "faraday"
require "json"
require "pg"

module Clickhouse
  class RepositoryCounts
    def initialize(connection, catalog, checkpoint, database:, mirror:)
      @connection = connection
      @catalog = catalog
      @checkpoint = checkpoint
      @database = database
      @mirror = mirror
      @raw = "_peerdb_raw_#{mirror}"
    end

    def run(limit: nil, delay: 0)
      raise ArgumentError, "expected a positive batch limit" if limit && limit < 1

      File.open("#{@checkpoint}.lock", "w", 0600) do |lock|
        raise "sync already running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        state = JSON.parse(File.read(@checkpoint)) if File.exist?(@checkpoint)
        raise "repository counts tables changed" if state && state.fetch("tables") != tables

        batches = 0
        if !state || state.fetch("after") < state.fetch("upper")
          source = yield
          state ||= start(source)
          while state.fetch("after") < state.fetch("upper")
            state["after"] = seed(source, state.fetch("after"), state.fetch("upper"))
            save(state)
            puts "Seeded through package #{state['after']}/#{state['upper']}"
            batches += 1
            return if batches == limit
            sleep delay if delay.positive?
          end
        end

        last = completed_batch
        raise "PeerDB batch counter moved backwards" if last < state.fetch("batch")
        while state.fetch("batch") < last
          high = [state.fetch("batch") + 100, last].min
          replay(state.fetch("batch"), high)
          state["batch"] = high
          save(state)
          puts "Replayed through PeerDB batch #{high}/#{last}"
          batches += 1
          return if batches == limit
        end
      end
    end

    def completed_batch
      result = @catalog.exec_params(<<~SQL, [@mirror])
        SELECT latest_batch_id_in_raw_table FROM metadata_last_sync_state WHERE job_name = $1
      SQL
      Integer(result.first.fetch("latest_batch_id_in_raw_table"))
    end

    def tables
      rows = query(<<~SQL).lines.map(&:chomp)
        SELECT uuid FROM system.tables
        WHERE (database = {db:String} AND name = {raw:String})
           OR (database = currentDatabase() AND name = 'repository_counts')
        ORDER BY database, name
      SQL
      raise "missing repository counts or PeerDB table" unless rows.size == 2
      rows
    end

    def start(source)
      batch = completed_batch
      upper = Integer(source.exec("SELECT max(id) FROM packages").first.fetch("max"))
      raise "missing PeerDB raw table" unless query("EXISTS TABLE {db:Identifier}.{raw:Identifier}").to_i == 1
      query(<<~SQL)
        CREATE TABLE repository_counts (
          id Int64, stargazers_count Nullable(Int32), forks_count Nullable(Int32), version Int64 DEFAULT 0
        ) ENGINE = ReplacingMergeTree(version) ORDER BY id
      SQL
      save("batch" => batch, "upper" => upper, "after" => 0, "tables" => tables)
    end

    def seed(source, low, high)
      sql = <<~SQL
        COPY (
          SELECT p.id, counts.stargazers_count, counts.forks_count
          FROM (SELECT id, repo_metadata FROM packages
                WHERE id > #{Integer(low)} AND id <= #{Integer(high)} ORDER BY id LIMIT 5000) p
          CROSS JOIN LATERAL json_to_record(p.repo_metadata) counts(stargazers_count integer, forks_count integer)
          ORDER BY p.id
        ) TO STDOUT
      SQL
      data = +""
      source.copy_data(sql) do
        while (row = source.get_copy_data)
          data << row
          low = row.to_i
        end
      end
      return high if data.empty?

      query("INSERT INTO repository_counts (id, stargazers_count, forks_count) FORMAT TabSeparated\n" + data)
      low
    end

    def replay(low, high)
      range = { low: low, high: high }
      verify_batches(range)
      query(File.read(File.join(__dir__, "repository_counts.sql")), range)
      # Retention can remove a batch during replay.
      verify_batches(range)
    end

    def verify_batches(range)
      count = query(<<~SQL, range)
        SELECT uniqExact(_peerdb_batch_id) FROM {db:Identifier}.{raw:Identifier}
        WHERE _peerdb_batch_id > {low:Int64} AND _peerdb_batch_id <= {high:Int64}
      SQL
      raise "missing PeerDB batches after #{range[:low]}" unless Integer(count) == range[:high] - range[:low]
    end

    def save(state)
      File.write("#{@checkpoint}.tmp", JSON.generate(state), perm: 0600)
      File.rename("#{@checkpoint}.tmp", @checkpoint)
      state
    end

    def query(sql, params = {})
      response = @connection.post do |request|
        request.body = sql
        request.params.update(wait_end_of_query: 1, async_insert: 0, max_threads: 3, param_db: @database, param_raw: @raw)
        params.each { |key, value| request.params["param_#{key}"] = value }
      end
      raise "ClickHouse HTTP #{response.status}: #{response.body.lines.first.to_s[0, 250]}" unless response.success?
      response.body
    end
  end
end
