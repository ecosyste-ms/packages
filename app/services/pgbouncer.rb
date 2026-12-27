class Pgbouncer
  # PgBouncer keeps prepared statements on its server connections, and after
  # DDL their plans fail with "cached plan must not change result type" until
  # each connection is replaced.
  def self.reconnect(config = ActiveRecord::Base.connection_db_config.configuration_hash)
    return false unless ENV['PGBOUNCER_RECONNECT'].present?

    transport = config.select { |key, _| key.to_s.start_with?('ssl') || key.to_s == 'gssencmode' }
    admin = PG.connect(**transport, host: config[:host], port: config[:port], user: config[:username],
                                    password: config[:password], dbname: 'pgbouncer')
    admin.exec("RECONNECT #{PG::Connection.quote_ident(config[:database])}")
    true
  rescue PG::Error => e
    warn "PgBouncer reconnect failed: #{e.message}"
    false
  ensure
    admin&.close
  end

  # Reconnects when the block applied a migration, including one that
  # committed before a later migration raised.
  def self.reconnect_if_migrated
    before = migrated_versions
    yield
  ensure
    puts 'PgBouncer server connections replaced' if migrated_versions != before && reconnect
  end

  def self.migrated_versions
    ActiveRecord::Base.connection_pool.migration_context.get_all_versions
  rescue ActiveRecord::NoDatabaseError
    nil
  end
end
