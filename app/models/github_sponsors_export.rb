class GithubSponsorsExport < ApplicationRecord
  class ReconciliationError < StandardError; end

  attr_readonly :plan, :payout_date

  def manifest
    { payout_date: payout_date, started_at: created_at.iso8601(6), published_at: updated_at.iso8601(6), rows: rows }
  end

  def self.run!(date = Date.current)
    export, allocations = transaction(isolation: :repeatable_read) do
      connection.execute("LOCK TABLE github_sponsors_exports IN SHARE ROW EXCLUSIVE MODE")
      allocations = Allocation.not_completed.order(:id).to_a
      allocation_ids = allocations.map(&:id)
      where(csv_data: nil).each do |pending|
        if pending.plan.fetch('allocation_ids').intersect?(allocation_ids)
          raise ReconciliationError, "Unfinished GitHub Sponsors payout from #{pending.payout_date}"
        end
      end
      groups = allocations.flat_map do |allocation|
        candidates = allocation.project_allocations.unpaid.joins(:project)
          .where(projects: { funding_rejected: [false, nil] })
          .platform('github.com').preload(:funding_source)
        plan_for(allocation, candidates)
      end
      [create!(payout_date: date, plan: { allocation_ids: allocation_ids, groups: groups }), allocations]
    end

    allocations.each { |allocation| allocation.payout(export: export) }
    export.publish!
    export
  rescue StandardError => error
    export&.update!(failure_reason: error.is_a?(ReconciliationError) ? error.message : error.class.name)
    raise
  end

  def self.plan_for(allocation, candidates)
    candidates.group_by(&:funding_source_id).sort.filter_map do |source_id, projects|
      source = projects.first.funding_source
      next if projects.sum(&:amount_cents) < source.minimum_donation_ammount_cents

      raise ReconciliationError, "Missing GitHub username for funding source #{source_id}" if source.name.blank?

      { 'allocation_id' => allocation.id, 'funding_source_id' => source_id,
        'username' => source.name, 'account' => allocation.fund.oc_project_slug,
        'projects' => projects.map { |p| [p.id, p.amount_cents] }.sort }
    end
  end

  def verify_allocation!(allocation, candidates)
    expected = plan.fetch('groups').select { |group| group['allocation_id'] == allocation.id }
    actual = self.class.plan_for(allocation, candidates)
    raise ReconciliationError, "GitHub Sponsors allocations changed for allocation #{allocation.id}" unless expected == actual
  end

  def record_expense!(projects, invitation)
    ids = projects.map(&:id).sort
    data = invitation.data
    recipient = projects.first.funding_source.clean_url.chomp('/')
    unless data.dig('account', 'slug') == projects.first.fund.oc_project_slug &&
           data.dig('payee', 'name').to_s.chomp('/').casecmp?(recipient) &&
           data['legacyId'].is_a?(Integer) && data['legacyId'].positive? && data['currency'] == 'USD' &&
           data['amount'] == projects.sum(&:amount_cents) && Array(data['aggregated_allocation_ids']).sort == ids &&
           %w[APPROVED PAID].include?(invitation.status)
      raise ReconciliationError, "Unconfirmed Open Collective expense for project allocations #{ids.join(', ')}"
    end

    update!(receipts: receipts.merge(ids.first.to_s => data.fetch('legacyId')))
  end

  def rows
    plan.fetch('groups').group_by { |group| group.fetch('funding_source_id') }.map do |source_id, groups|
      expenses = groups.map do |group|
        projects = group.fetch('projects')
        expense_id = receipts.fetch(projects.first.first.to_s) do
          raise ReconciliationError, "Missing Open Collective expense for #{group.fetch('username')} in #{group.fetch('account')} (allocation #{group.fetch('allocation_id')})"
        end
        { expense_id: expense_id, account: group.fetch('account'), project_allocation_ids: projects.map(&:first),
          amount_cents: projects.sum(&:last) }
      end
      cents = expenses.sum { |expense| expense.fetch(:amount_cents) }
      { funding_source_id: source_id, username: groups.first.fetch('username'), amount_cents: cents,
        amount_usd: cents / 100, expenses: expenses }
    end.sort_by { |row| [-row.fetch(:amount_cents), row.fetch(:funding_source_id)] }
  end

  def publish!
    raise ReconciliationError, "Duplicate Open Collective expense in payout #{payout_date}" unless receipts.values.uniq.size == receipts.size

    csv = CSV.generate do |out|
      out << Allocation::GITHUB_SPONSORS_CSV_HEADERS
      rows.each { |row| out << row.values_at(:username, :amount_usd) }
    end
    update!(csv_data: csv)
  end

  def self.legacy_date?(date)
    date < Date.current && !where(payout_date: ..date).exists?
  end
end
