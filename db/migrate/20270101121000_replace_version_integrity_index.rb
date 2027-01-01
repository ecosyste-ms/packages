class ReplaceVersionIntegrityIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  BTREE_INDEX = "index_versions_on_integrity"
  HASH_INDEX = "index_versions_on_integrity_hash"

  def up
    replace_index(BTREE_INDEX, HASH_INDEX, :hash)
  end

  def down
    replace_index(HASH_INDEX, BTREE_INDEX, :btree)
  end

  def replace_index(old_name, new_name, method)
    indexes = connection.indexes(:versions)
    return if indexes.none? { |index| index.name == old_name } && replacement_ready?(indexes, new_name, method)

    timeout = connection.select_value("SHOW statement_timeout")
    execute "SET statement_timeout TO 0"

    # An interrupted concurrent build can leave an invalid index under the new name.
    if index_exists?(:versions, nil, name: new_name, valid: false)
      remove_index :versions, name: new_name, algorithm: :concurrently
    end
    add_index :versions, :integrity, name: new_name, using: method, where: "integrity IS NOT NULL",
      algorithm: :concurrently, if_not_exists: true

    unless replacement_ready?(connection.indexes(:versions), new_name, method)
      raise "Unexpected or invalid index #{new_name}"
    end

    remove_index :versions, name: old_name, algorithm: :concurrently, if_exists: true
  ensure
    execute "SET statement_timeout TO #{connection.quote(timeout)}" if timeout
  end

  def replacement_ready?(indexes, name, method)
    index = indexes.find { |candidate| candidate.name == name }
    index&.valid? && index.using == method && index.columns == ["integrity"] &&
      index.where == "(integrity IS NOT NULL)"
  end
end
