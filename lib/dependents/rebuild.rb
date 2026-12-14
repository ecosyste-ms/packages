require "faraday"
require "json"

module Dependents
  class Rebuild
    RANGE_SIZE = 260_000_000
    VIEWS = {
      "edges" => ["edges", "target, source, kind, current_edge"],
      "all_counts" => ["counts", "target AS id, historical, current_count"],
      "ranked" => ["ranked", "target, source, current_edge, downloads, released, by_count"]
    }.freeze
    WORK_TABLES = %w[rebuild_catalog rebuild_names rebuild_versions rebuild_ranges rebuild_data rebuild_initial].freeze

    def initialize(connection, source:, range_size: RANGE_SIZE)
      @connection = connection
      @source = source
      @range_size = Integer(range_size)
      raise ArgumentError, "invalid range size" unless @range_size.positive?
    end

    def run(rollback: false)
      query("CREATE TABLE rebuild_lock ENGINE = Memory AS SELECT now() AS started")
      begin
        return swap if rollback

        tables = query("SELECT name, engine FROM system.tables WHERE database = currentDatabase()").lines.to_h do |line|
          line.chomp.split("\t")
        end
        raise "unfinished rebuild tables" if WORK_TABLES.intersect?(tables.keys)
        build(tables)
      ensure
        query("DROP TABLE rebuild_lock")
      end
    end

    def build(tables)
      high = Integer(query("SELECT max(id) FROM {snapshot:Identifier}.dependencies"))
      raise "empty dependencies" unless high.positive?

      execute("prepare")
      1.step(high, @range_size) do |first|
        last = [first + @range_size - 1, high].min
        puts "Dependencies #{first} through #{last}"
        execute("resolve", low: first, high: last)
      end
      execute("rebuild")
      publish(tables)
    ensure
      WORK_TABLES.each { |name| query("DROP TABLE IF EXISTS #{name}") }
    end

    def execute(name, params = {})
      File.read(File.join(__dir__, "#{name}.sql")).split(/;\s*$/).each do |statement|
        query(statement.strip, params) unless statement.strip.empty?
      end
    end

    def publish(tables)
      first_build = !tables.key?("serving") && !VIEWS.keys.intersect?(tables.keys)
      if first_build
        query("RENAME TABLE rebuild_data TO serving")
      elsif !tables.key?("serving")
        import_existing
      end

      VIEWS.each_key do |name|
        next if tables[name] == "View"

        if tables.key?(name)
          create_view("legacy_#{name}", name) unless tables["legacy_#{name}"] == "View"
          query("EXCHANGE TABLES #{name} AND legacy_#{name}")
        else
          create_view(name, name)
        end
      end

      return if first_build

      query("DROP TABLE IF EXISTS previous_serving")
      query("RENAME TABLE rebuild_data TO previous_serving")
      swap
    end

    def import_existing
      # Keep each old result identical while the three names become views.
      query("CREATE TABLE rebuild_initial AS rebuild_data")
      VIEWS.each do |name, (section, projection)|
        columns = projection.sub("target AS id", "target")
        fields = projection.sub("target AS id", "id")
        query("INSERT INTO rebuild_initial (section, #{columns}) SELECT '#{section}', #{fields} FROM #{name}")
      end
      query("RENAME TABLE rebuild_initial TO serving")
    end

    def create_view(view, name)
      section, projection = VIEWS.fetch(name)
      query("CREATE VIEW #{view} SQL SECURITY INVOKER AS SELECT #{projection} FROM serving WHERE section = '#{section}'")
    end

    def swap
      query("EXCHANGE TABLES serving AND previous_serving")
    end

    def query(sql, params = {})
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      response = @connection.post do |request|
        request.body = sql
        request.params.update(param_snapshot: @source, wait_end_of_query: 1, max_memory_usage: 105_000_000_000,
          max_threads: 6, max_insert_threads: 2, join_use_nulls: 0,
          max_bytes_before_external_group_by: 2_000_000_000, max_bytes_before_external_sort: 2_000_000_000)
        params.each { |key, value| request.params["param_#{key}"] = value }
      end
      raise "ClickHouse HTTP #{response.status}: #{response.body.lines.first.to_s[0, 300]}" unless response.success?

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      stats = JSON.parse(response.headers["X-ClickHouse-Summary"] || "{}")
      puts "#{sql.lines.first.strip} (#{elapsed.round(2)}s, #{stats['written_rows'].to_i} rows written)"
      response.body
    end
  end
end
