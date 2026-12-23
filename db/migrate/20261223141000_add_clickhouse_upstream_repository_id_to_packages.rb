class AddClickhouseUpstreamRepositoryIdToPackages < ActiveRecord::Migration[8.1]
  def change
    add_column :packages, :clickhouse_upstream_repository_id, :bigint
  end
end
