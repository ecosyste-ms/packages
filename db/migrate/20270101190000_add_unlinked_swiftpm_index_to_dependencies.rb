class AddUnlinkedSwiftpmIndexToDependencies < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_dependencies_on_unlinked_swiftpm_package_name"

  def up
    timeout = connection.select_value("SHOW statement_timeout")
    execute "SET statement_timeout TO 0"

    # An interrupted concurrent build can leave an invalid index under this name.
    if index_exists?(:dependencies, nil, name: INDEX, valid: false)
      remove_index :dependencies, name: INDEX, algorithm: :concurrently
    end
    add_index :dependencies, :package_name, name: INDEX,
      where: "ecosystem = 'swiftpm' AND package_id IS NULL", algorithm: :concurrently, if_not_exists: true
  ensure
    execute "SET statement_timeout TO #{connection.quote(timeout)}" if timeout
  end

  def down
    remove_index :dependencies, name: INDEX, algorithm: :concurrently, if_exists: true
  end
end
