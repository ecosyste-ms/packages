class DailyDependentCountPublisher < DependentCountPublisher
  MAX_CANDIDATES = 150_000
  WRITE_SIZE = 400
  ROWS_PER_SECOND = 150

  def run_daily(apply: false)
    generation = serving_uuid
    snapshot = ClickhouseDependents.query(<<~SQL).fetch(0)
      SELECT toUInt8(min(counted_at) >= toStartOfDay(now('UTC'))) AS fresh
      FROM serving WHERE section = 'counts'
    SQL
    raise "no fresh dependent counts" unless Integer(snapshot.fetch("fresh")) == 1

    # Compare against the mirror so missed writes are candidates again on the next rebuild.
    candidates = ClickhouseDependents.query(<<~SQL)
      SELECT target AS id, registry_id, historical, stored_count FROM serving
      WHERE section = 'counts' AND (stored_count IS NULL OR historical != stored_count)
      ORDER BY target LIMIT #{MAX_CANDIDATES + 1}
    SQL
    raise "unexpected number of dependent count changes" if candidates.size > MAX_CANDIDATES
    raise "serving table changed" unless serving_uuid == generation

    groups = Hash.new { |hash, key| hash[key] = Hash.new(0) }
    report = { mode: apply ? "apply" : "dry_run", serving_uuid: generation, groups: groups,
               candidates: candidates.size, written: 0, conflicts: 0 }
    candidates.each_slice(BATCH_SIZE) do |rows|
      expected = rows.to_h { |row| [Integer(row.fetch("id")), row.fetch("stored_count")] }
      packages = Package.left_joins(:registry).where(id: expected.keys)
                        .pluck(:id, :registry_id, :dependent_packages_count, "registries.ecosystem")
      changes = differences(packages, rows, groups)
      conflicts, changes = changes.partition { |id, _, old, _| expected.fetch(id) != old }
      report[:conflicts] += conflicts.size
      next unless apply

      changes.each_slice(WRITE_SIZE) do |batch|
        raise "serving table changed" unless serving_uuid == generation
        check_replication!
        written = Package.transaction do
          Package.connection.execute("SET LOCAL lock_timeout = '1s'")
          Package.connection.execute("SET LOCAL statement_timeout = '15s'")
          publish(batch)
        end
        report[:written] += written
        report[:conflicts] += batch.size - written
        sleep(batch.size.fdiv(ROWS_PER_SECOND))
      end
    end
    report
  end

  def check_replication!
    slot = ENV.fetch("PEERDB_SLOT")
    healthy = Package.connection.select_value(Package.sanitize_sql_array([<<~SQL, slot]))
      SELECT active AND wal_status = 'reserved'
        AND pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) < 256000000
        AND pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) < 2000000000
      FROM pg_replication_slots WHERE slot_name = ?
    SQL
    raise "unhealthy PeerDB replication slot" unless healthy
  end
end
