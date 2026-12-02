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
    date = Date.current
    export = GithubSponsorsExport.find_by(payout_date: date) || GithubSponsorsExport.run!(date)
    raise "GitHub Sponsors payout #{date} requires reconciliation: #{export.failure_reason.presence || 'run incomplete'}" unless export.csv_data

    AllocationMailer.github_sponsors_csv("benjam@opencollective.com", export).deliver_now
  end

  task complete_allocations: :environment do
    Invitation.delete_expired
    Allocation.not_completed.each(&:complete!)
  end

  task update_stats: :environment do
    Fund.find_each(&:update_stats)
  end
end