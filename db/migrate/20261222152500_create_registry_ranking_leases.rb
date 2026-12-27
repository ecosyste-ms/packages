class CreateRegistryRankingLeases < ActiveRecord::Migration[8.1]
  def change
    create_table :registry_ranking_leases, primary_key: :registry_id, id: :bigint, default: nil do |t|
      t.uuid :token, null: false
      t.timestamptz :expires_at, null: false
    end
    add_foreign_key :registry_ranking_leases, :registries, on_delete: :cascade
  end
end
