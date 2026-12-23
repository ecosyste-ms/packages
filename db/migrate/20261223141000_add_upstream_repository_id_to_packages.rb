class AddUpstreamRepositoryIdToPackages < ActiveRecord::Migration[8.1]
  def change
    add_column :packages, :upstream_repository_id, :bigint
  end
end
