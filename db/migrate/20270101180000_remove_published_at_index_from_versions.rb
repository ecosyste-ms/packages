class RemovePublishedAtIndexFromVersions < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    remove_index :versions, name: "index_versions_on_published_at", algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :versions, :published_at, name: "index_versions_on_published_at", algorithm: :concurrently, if_not_exists: true
  end
end
