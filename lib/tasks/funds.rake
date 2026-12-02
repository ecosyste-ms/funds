namespace :funds do
  task sync_least_recent: :environment do
    Fund.sync_least_recently_synced
  end

  task sync_transactions: :environment do
    Fund.with_project.find_each(&:sync_transactions)
  end

  task run_allocations: :environment do
    Fund.all.find_each(&:allocate_to_projects)
    Allocation.not_completed.find_each(&:send_invitations)
  end

  task payout: :environment do
    GithubSponsorsExport.run! do |export|
      AllocationMailer.github_sponsors_csv("benjam@opencollective.com", export).deliver_now
    end
  end

  task complete_allocations: :environment do
    GithubSponsorsExport.with_payout_lock do
      pending = GithubSponsorsExport.where(csv_data: nil).order(:payout_date).to_a
      held = pending.flat_map { |export| export.plan.fetch('groups').pluck('allocation_id') }.uniq
      Invitation.joins(:project_allocation).where.not(project_allocations: { allocation_id: held }).delete_expired
      Allocation.not_completed.where.not(id: held).each(&:complete!)
      if held.any?
        raise GithubSponsorsExport::ReconciliationError, "Month-end close held allocations for unpublished payouts: #{pending.map(&:payout_date).join(', ')}"
      end
    end
  end

  task update_stats: :environment do
    Fund.find_each(&:update_stats)
  end
end