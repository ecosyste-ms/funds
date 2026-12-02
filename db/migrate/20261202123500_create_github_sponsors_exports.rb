class CreateGithubSponsorsExports < ActiveRecord::Migration[8.1]
  def change
    create_table :github_sponsors_exports do |t|
      t.date :payout_date, null: false, index: { unique: true }
      t.jsonb :plan, null: false
      t.jsonb :receipts, null: false, default: {}
      t.text :failure_reason
      t.text :csv_data
      t.timestamps
    end
  end
end
