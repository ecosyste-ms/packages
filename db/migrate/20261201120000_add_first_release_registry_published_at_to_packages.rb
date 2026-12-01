class AddFirstReleaseRegistryPublishedAtToPackages < ActiveRecord::Migration[8.1]
  def change
    add_column :packages, :first_release_registry_published_at, :datetime
  end
end
