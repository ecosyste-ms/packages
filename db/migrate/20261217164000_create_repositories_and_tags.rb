class CreateRepositoriesAndTags < ActiveRecord::Migration[8.1]
  def change
    create_table :repositories, id: :bigint, default: nil do |t|
      t.json :metadata, null: false, default: {}
      t.datetime :tags_synced_at
      t.timestamps
    end

    create_table :tags, primary_key: [:repository_id, :position] do |t|
      t.bigint :repository_id, null: false
      t.integer :position, null: false
      t.json :metadata, null: false
      t.virtual :version_number, type: :string, stored: true, as: <<~SQL
        CASE WHEN json_typeof(metadata -> 'name') = 'string'
          THEN regexp_replace(metadata ->> 'name', '^v', '')
        END
      SQL
      # Long tag names can exceed PostgreSQL's B-tree entry limit.
      t.index [:repository_id, :version_number, :position], where: "octet_length(version_number) <= 2048"
    end

    add_foreign_key :tags, :repositories, on_delete: :cascade
  end
end
