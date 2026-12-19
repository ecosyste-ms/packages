class AddMetadataSyncedAtToRepositories < ActiveRecord::Migration[8.1]
  def change
    add_column :repositories, :metadata_synced_at, :datetime
  end
end
