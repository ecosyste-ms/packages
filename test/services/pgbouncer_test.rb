require 'test_helper'

class PgbouncerTest < ActiveSupport::TestCase
  CONFIG = { host: 'db.example', port: 6432, username: 'app', password: 'secret', database: 'packages_production' }.freeze

  teardown { ENV.delete('PGBOUNCER_RECONNECT') }

  test 'does nothing unless enabled' do
    PG.expects(:connect).never

    assert_equal false, Pgbouncer.reconnect(CONFIG)
  end

  test 'reconnects the application database through the admin console' do
    ENV['PGBOUNCER_RECONNECT'] = '1'
    admin = mock
    PG.expects(:connect).with(host: 'db.example', port: 6432, user: 'app', password: 'secret', dbname: 'pgbouncer').returns(admin)
    admin.expects(:exec).with('RECONNECT "packages_production"')
    admin.expects(:close)

    assert_equal true, Pgbouncer.reconnect(CONFIG)
  end

  test 'the admin connection keeps the configured TLS options' do
    ENV['PGBOUNCER_RECONNECT'] = '1'
    admin = stub(exec: nil, close: nil)
    PG.expects(:connect).with(has_entries(sslmode: 'verify-full', sslrootcert: '/etc/ca.pem', dbname: 'pgbouncer')).returns(admin)

    Pgbouncer.reconnect(CONFIG.merge(sslmode: 'verify-full', sslrootcert: '/etc/ca.pem', prepared_statements: true))
  end

  test 'reconnects when a migration committed before a later one raised' do
    Pgbouncer.expects(:reconnect).once.returns(false)

    assert_raises(RuntimeError) do
      Pgbouncer.reconnect_if_migrated do
        ActiveRecord::Base.connection_pool.schema_migration.create_version('20990101000000')
        raise 'later migration failed'
      end
    end
  end

  test 'does not reconnect when no migration ran' do
    Pgbouncer.expects(:reconnect).never

    Pgbouncer.reconnect_if_migrated { }
  end

  test 'a database that does not exist yet is left for the migration to create' do
    ActiveRecord::MigrationContext.any_instance.stubs(:get_all_versions).raises(ActiveRecord::NoDatabaseError)
    Pgbouncer.expects(:reconnect).never

    assert_equal :migrated, Pgbouncer.reconnect_if_migrated { :migrated }
  end

  test 'a refused admin connection does not raise' do
    ENV['PGBOUNCER_RECONNECT'] = '1'
    PG.expects(:connect).raises(PG::ConnectionBad, 'not allowed')

    assert_equal false, Pgbouncer.reconnect(CONFIG)
  end
end
