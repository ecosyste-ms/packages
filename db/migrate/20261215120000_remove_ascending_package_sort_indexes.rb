class RemoveAscendingPackageSortIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEXES = {
    'index_packages_on_registry_id_and_downloads' => [:registry_id, :downloads],
    'index_packages_on_registry_id_and_dependent_packages_count' => [:registry_id, :dependent_packages_count],
    'index_packages_on_registry_id_and_dependent_repos_count' => [:registry_id, :dependent_repos_count],
  }.freeze

  def up
    INDEXES.each_key do |name|
      remove_index :packages, name: name, algorithm: :concurrently, if_exists: true
    end
  end

  def down
    ActiveRecord::Base.connection.execute('SET statement_timeout TO 0')

    INDEXES.each do |name, columns|
      add_index :packages, columns, name: name, algorithm: :concurrently, if_not_exists: true
    end
  end
end
