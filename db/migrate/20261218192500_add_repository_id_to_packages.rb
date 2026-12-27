class AddRepositoryIdToPackages < ActiveRecord::Migration[8.1]
  def change
    add_column :packages, :repository_id, :bigint
  end
end
