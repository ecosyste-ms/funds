class AddBalanceAndCommittedCentsToAllocations < ActiveRecord::Migration[8.1]
  def change
    add_column :allocations, :balance_cents, :bigint
    add_column :allocations, :committed_cents, :bigint
  end
end
