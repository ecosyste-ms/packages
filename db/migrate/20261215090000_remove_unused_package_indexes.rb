class RemoveUnusedPackageIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    remove_index :packages, name: 'index_packages_on_repository_url', algorithm: :concurrently, if_exists: true
    remove_index :packages, name: 'index_packages_on_first_release_published_at', algorithm: :concurrently, if_exists: true
  end

  def down
    ActiveRecord::Base.connection.execute('SET statement_timeout TO 0')

    add_index :packages, :repository_url, algorithm: :concurrently, if_not_exists: true
    add_index :packages, :first_release_published_at, algorithm: :concurrently, if_not_exists: true
  end
end
