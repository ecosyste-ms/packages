class AddLastStatusCheckedAtToPackages < ActiveRecord::Migration[8.1]
  def change
    add_column :packages, :last_status_checked_at, :datetime
  end
end
