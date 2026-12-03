class AddEmailTrackingToGithubSponsorsExports < ActiveRecord::Migration[8.1]
  def change
    add_column :github_sponsors_exports, :email_pending, :boolean, default: false, null: false
    add_column :github_sponsors_exports, :emailed_at, :datetime
    add_column :github_sponsors_exports, :email_attempted_at, :datetime
  end
end
