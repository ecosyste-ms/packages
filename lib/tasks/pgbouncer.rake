namespace :db do
  desc 'Run pending migrations, then replace PgBouncer server connections if any ran'
  task migrate_and_reconnect: :environment do
    Pgbouncer.reconnect_if_migrated { Rake::Task['db:migrate'].invoke }
  end
end
