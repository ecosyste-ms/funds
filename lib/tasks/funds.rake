namespace :funds do
  desc 'Update registered Open Collective webhooks to use the signed callback URL'
  task :update_webhook_urls, [:start_id] => :environment do |_task, args|
    Fund.with_project.where.not(oc_webhook_id: [nil, '']).find_each(start: args[:start_id]) do |fund|
      failure = "Could not update webhook for fund #{fund.id}"
      begin
        updated = fund.setup_webhook(update_existing: true)
      rescue StandardError
        raise failure
      end
      raise failure unless updated
    end
  end

  task sync_least_recent: :environment do
    Fund.sync_least_recently_synced
  end

  task sync_transactions: :environment do
    failures = []
    Fund.with_project.find_each do |fund|
      fund.sync_transactions
    rescue StandardError => error
      Rails.logger.error("Ledger import failed for #{fund.slug}: #{error.class}: #{error.message}")
      failures << "#{fund.slug}: #{error.message}"
    end
    raise Fund::TransactionImport::Error, failures.join("\n") if failures.any?
  end

  task run_allocations: :environment do
    failures = []
    Fund.all.find_each do |fund|
      next unless fund.allocation_due?

      committed = fund.committed_cents
      fund.sync_transactions if fund.opencollective_project_id.present?
      fund.allocate_to_projects(committed: committed)
    rescue StandardError => error
      Rails.logger.error("Allocation failed for #{fund.slug}: #{error.class}: #{error.message}")
      failures << "#{fund.slug}: #{error.class}: #{error.message}"
    end
    Allocation.not_completed.find_each(&:send_invitations)
    raise Fund::AllocationError, "Allocation skipped for funds:\n#{failures.join("\n")}" if failures.any?
  end

  desc 'Refresh the status of every Open Collective expense that has not reached a final state'
  task sync_open_expenses: :environment do
    Invitation.sync_open_expenses
  end

  desc 'Email maintainers the link to any open expense draft they have not been sent'
  task send_expense_emails: :environment do
    Invitation.send_pending_expense_emails
  end

  desc 'Resolve pending payout attempts against Open Collective by their reference'
  task reconcile_payouts: :environment do
    PayoutReconciliation.run
  end

  task payout: :environment do
    payout_error = nil
    begin
      GithubSponsorsExport.run!
    rescue StandardError => error
      payout_error = error
    end
    email_failures = GithubSponsorsExport.email_pending_csvs
    raise payout_error if payout_error
    raise GithubSponsorsExport::ReconciliationError, "GitHub Sponsors CSV email failed for #{email_failures.join(', ')}" if email_failures.any?
  end

  desc 'Email any published GitHub Sponsors CSV that has not been sent yet'
  task email_sponsors_csv: :environment do
    email_failures = GithubSponsorsExport.email_pending_csvs
    raise GithubSponsorsExport::ReconciliationError, "GitHub Sponsors CSV email failed for #{email_failures.join(', ')}" if email_failures.any?
  end

  task complete_allocations: :environment do
    GithubSponsorsExport.with_payout_lock do
      pending = GithubSponsorsExport.where(csv_data: nil).order(:payout_date).to_a
      attempts = ProjectAllocationEvent.where(event_type: ProjectAllocationEvent::ATTEMPT_EVENTS, status: 'pending')
        .where(allocation_id: Allocation.not_completed.select(:id)).order(:id).to_a
      export_held = pending.flat_map { |export| export.plan.fetch('groups').pluck('allocation_id') }
      held = (export_held + attempts.map(&:allocation_id)).uniq
      unresolved = Invitation.joins(:project_allocation).where.not(project_allocations: { allocation_id: held }).delete_expired
      draft_held = Allocation.not_completed.where(id: unresolved).pluck(:id)
      Allocation.not_completed.where.not(id: held + draft_held).each do |allocation|
        allocation.complete!.each do |pa|
          puts "Allocation #{allocation.id} closed with project allocation #{pa.id} unpaid (#{pa.amount_cents} cents)"
        end
      end
      reasons = []
      reasons << "unpublished payouts: #{pending.map(&:payout_date).join(', ')}" if export_held.any?
      reasons << "pending payout attempts: #{attempts.map(&:payout_reference).join(', ')}" if attempts.any?
      reasons << "expired drafts that could not be confirmed and deleted in allocations #{draft_held.join(', ')}" if draft_held.any?
      if reasons.any?
        raise GithubSponsorsExport::ReconciliationError, "Month-end close held allocations for #{reasons.join('; ')}"
      end
    end
  end

  task update_stats: :environment do
    Fund.find_each(&:update_stats)
  end
end
