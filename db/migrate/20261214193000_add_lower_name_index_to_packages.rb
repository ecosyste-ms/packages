class AddLowerNameIndexToPackages < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = 'index_packages_on_registry_id_and_lower_name'

  # Packagist fallbacks look packages up by lower(name) within a registry,
  # and the name_prefix scope matches lower(name) LIKE 'prefix%'. Without an
  # index on that expression each lookup filters every row of the registry.
  # text_pattern_ops lets the same index serve the LIKE prefix match under
  # any collation, as well as the equality lookups.
  def up
    ActiveRecord::Base.connection.execute('SET statement_timeout TO 0')
    # A failed concurrent build leaves an invalid index behind, which if_not_exists would otherwise accept
    remove_index :packages, name: INDEX_NAME, algorithm: :concurrently if invalid_index?
    add_index :packages, 'registry_id, (lower(name)) text_pattern_ops',
              name: INDEX_NAME,
              algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :packages, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end

  private

  def invalid_index?
    select_value(<<~SQL) == false
      SELECT pg_index.indisvalid FROM pg_index
      JOIN pg_class ON pg_class.oid = pg_index.indexrelid
      WHERE pg_class.relname = #{connection.quote(INDEX_NAME)}
    SQL
  end
end
