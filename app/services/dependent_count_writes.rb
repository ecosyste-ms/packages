module DependentCountWrites
  WRITE_SIZE = 400
  ROWS_PER_SECOND = 150

  def write_batches(changes, generation, report)
    changes.each_slice(WRITE_SIZE) do |batch|
      raise "serving table changed" unless serving_uuid == generation
      check_replication!
      yield if block_given?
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
