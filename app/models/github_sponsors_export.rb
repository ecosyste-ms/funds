class GithubSponsorsExport < ApplicationRecord
  class ReconciliationError < StandardError; end

  attr_readonly :plan, :payout_date

  def manifest
    { payout_date: payout_date, started_at: created_at.iso8601(6), published_at: updated_at.iso8601(6), rows: rows }
  end

  def self.run!(date = Date.current)
    incomplete = []
    result = with_payout_lock do
      # A published export whose other payouts failed is resumed until they succeed or month-end close completes them.
      where.not(csv_data: nil).where.not(failure_reason: [nil, '']).order(:payout_date).each do |export|
        incomplete.concat(export.resume!)
      end

      pending = where(csv_data: nil).order(:payout_date).to_a
      pending.each { |export| incomplete.concat(export.resume!) }

      if pending.any?
        next pending.last if pending.last.payout_date == date || date.day != 15
        previous_ids = pending.flat_map { |export| export.plan.fetch('allocation_ids') }
        next pending.last unless Allocation.not_completed.where.not(id: previous_ids).exists?
      end
      export = find_by(payout_date: date) || snapshot!(date)
      incomplete.concat(export.resume!) unless export.csv_data
      export
    end
    raise Allocation::PayoutIncomplete, incomplete.join("\n") if incomplete.any?
    result
  end

  def self.with_payout_lock
    connection_pool.with_connection do |db|
      key = "hashtextextended('funds.github_sponsors_payout', 0)"
      acquired = db.select_value("SELECT pg_try_advisory_lock(#{key})")
      raise ReconciliationError, 'A payout or month-end close is already running' unless acquired
      begin
        yield
      ensure
        db.select_value("SELECT pg_advisory_unlock(#{key})")
      end
    end
  end

  def self.snapshot!(date)
    transaction(isolation: :repeatable_read) do
      allocations = Allocation.not_completed.order(:id).to_a
      groups = allocations.flat_map do |allocation|
        candidates = allocation.project_allocations.unpaid.joins(:project)
          .where(projects: { funding_rejected: [false, nil] })
          .platform('github.com').preload(:funding_source)
        plan_for(allocation, candidates)
      end
      create!(payout_date: date, plan: { allocation_ids: allocations.map(&:id), groups: groups })
    end
  end

  def resume!
    incomplete = []
    Allocation.where(id: plan.fetch('allocation_ids')).not_completed.find_each do |allocation|
      allocation.payout(export: self)
    rescue Allocation::PayoutIncomplete => error
      incomplete << error.message
    end
    publish! unless csv_data
    # update_column leaves updated_at, the manifest's published_at, unchanged.
    update_column(:failure_reason, incomplete.join("\n").presence)
    incomplete
  rescue StandardError => error
    reason = error.is_a?(ReconciliationError) ? error.message : error.class.name
    update_column(:failure_reason, [reason, *incomplete].join("\n"))
    raise ReconciliationError, [error.message, *incomplete].join("\n") if error.is_a?(ReconciliationError) && incomplete.present?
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

  def pay_planned_groups!(allocation, records, failures = nil)
    planned_ids = Set.new
    plan.fetch('groups').each do |group|
      next unless group.fetch('allocation_id') == allocation.id
      ids = group.fetch('projects').map(&:first)
      planned_ids.merge(ids)
      next if receipts.key?(ids.first.to_s)

      projects = records.values_at(*ids).compact
      allocation.isolate_payout(projects, failures) do
        eligible = projects.select { |pa| pa.funding_source&.platform == 'github.com' && !pa.funding_rejected? }
        unless self.class.plan_for(allocation, eligible) == [group] && projects.none?(&:paid?)
          raise ReconciliationError, "GitHub Sponsors allocations changed for #{group.fetch('username')} in allocation #{allocation.id}"
        end
        allocation.pay_proxy_group(projects, projects.sum(&:amount_cents), export: self)
      rescue ReconciliationError => error
        projects.each { |pa| pa.log_event('payout_failed', status: 'error', message: error.message) }
      end
    end
    planned_ids
  end

  def record_expense!(projects, invitation)
    ids = projects.map(&:id).sort
    data = invitation.data
    vendor = ProxyCollective.find_by_website(projects.first.funding_source.url)
    unless data.dig('account', 'slug') == projects.first.fund.oc_project_slug &&
           vendor && data.dig('payee', 'slug') == vendor.slug &&
           data['legacyId'].is_a?(Integer) && data['legacyId'].positive? && data['currency'] == 'USD' &&
           data['amount'] == projects.sum(&:amount_cents) && Array(data['aggregated_allocation_ids']).sort == ids &&
           Invitation::APPROVED_EXPENSE_STATUSES.include?(invitation.status)
      raise ReconciliationError, "Unconfirmed Open Collective expense for project allocations #{ids.join(', ')}"
    end

    update!(receipts: receipts.merge(ids.first.to_s => data.fetch('legacyId')))
  end

  def rows
    plan.fetch('groups').group_by { |group| group.fetch('username').downcase }.values.map do |groups|
      expenses = groups.map do |group|
        projects = group.fetch('projects')
        expense_id = receipts.fetch(projects.first.first.to_s) do
          raise ReconciliationError, "Missing Open Collective expense for #{group.fetch('username')} in #{group.fetch('account')} (allocation #{group.fetch('allocation_id')})"
        end
        { expense_id: expense_id, funding_source_id: group.fetch('funding_source_id'), account: group.fetch('account'), project_allocation_ids: projects.map(&:first),
          amount_cents: projects.sum(&:last) }
      end
      cents = expenses.sum { |expense| expense.fetch(:amount_cents) }
      { funding_source_id: groups.first.fetch('funding_source_id'), username: groups.first.fetch('username'), amount_cents: cents,
        amount_usd: cents / 100, expenses: expenses }
    end.sort_by { |row| [-row.fetch(:amount_cents), row.fetch(:funding_source_id)] }
  end

  def publish!
    raise ReconciliationError, "Duplicate Open Collective expense in payout #{payout_date}" unless receipts.values.uniq.size == receipts.size

    csv = CSV.generate do |out|
      out << Allocation::GITHUB_SPONSORS_CSV_HEADERS
      rows.each { |row| out << row.values_at(:username, :amount_usd) }
    end
    update!(csv_data: csv, failure_reason: nil, email_pending: true)
  end

  CSV_RECIPIENT = 'benjam@opencollective.com'.freeze

  # Returns the payout dates whose email failed or needs confirming; failed sends are retried on the next run.
  def self.email_pending_csvs
    where(email_pending: true).where.not(csv_data: nil).order(:payout_date).filter_map do |export|
      export.email_csv!
      nil
    rescue StandardError => error
      Rails.logger.error("GitHub Sponsors CSV email for #{export.payout_date} failed: #{error.class}: #{error.message}")
      "#{export.payout_date}: #{error.is_a?(ReconciliationError) ? error.message : error.class}"
    end
  end

  # The attempt is committed before sending. A send that raises clears it and is retried; a send
  # interrupted before the result is saved leaves it set, so the CSV is not sent a second time
  # until someone confirms whether the first copy arrived and clears email_attempted_at.
  # update_columns leaves updated_at, the manifest's published_at, unchanged.
  def email_csv!
    claimed = with_lock do
      next false unless email_pending?
      if email_attempted_at
        raise ReconciliationError, "confirm whether the email sent at #{email_attempted_at.iso8601} arrived, then clear email_attempted_at"
      end
      update_columns(email_attempted_at: Time.current)
    end
    return unless claimed

    begin
      AllocationMailer.github_sponsors_csv(CSV_RECIPIENT, self).deliver_now
    rescue StandardError
      update_columns(email_attempted_at: nil)
      raise
    end
    update_columns(email_pending: false, emailed_at: Time.current, email_attempted_at: nil)
  end

  def self.legacy_date?(date)
    date < Date.current && !where(payout_date: ..date).exists?
  end
end
