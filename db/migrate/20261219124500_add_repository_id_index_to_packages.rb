class AddRepositoryIdIndexToPackages < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_packages_on_repository_id_and_registry_id"

  def up
    timeout = connection.select_value("SHOW statement_timeout")
    execute "SET statement_timeout TO 0"
    # A failed concurrent build can leave an invalid index that blocks a retry.
    down if index_exists?(:packages, nil, name: INDEX_NAME, valid: false)
    add_index :packages, [:repository_id, :registry_id], name: INDEX_NAME,
      where: "repository_id IS NOT NULL", algorithm: :concurrently, if_not_exists: true
  ensure
    execute "SET statement_timeout TO #{connection.quote(timeout)}" if timeout
  end

  def down
    remove_index :packages, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end
end
