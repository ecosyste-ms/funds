class Allocation < ApplicationRecord
  belongs_to :fund
  has_many :project_allocations, dependent: :destroy
  has_many :projects, through: :project_allocations
  has_many :funding_sources, through: :project_allocations

  scope :displayable, -> { where('funded_projects_count > 0') }
  scope :completed, -> { where.not(completed_at: nil) }
  scope :not_completed, -> { where(completed_at: nil) }
  scope :not_completed_as_of, ->(time) { where(created_at: ..time).where('completed_at IS NULL OR completed_at > ?', time) }

  validates_uniqueness_of :slug, scope: :fund_id

  before_create :set_slug

  def to_s
    name
  end

  def name
    created_at.strftime('%B-%Y')
  end

  def to_param
    slug
  end

  def set_slug
    self.slug = name.parameterize
  end

  def completed?
    completed_at.present?
  end

  # Unpaid allocations roll into next month's balance; record each one so the roll-over is visible later.
  CLOSED_EXPENSE_STATUSES = %w[REJECTED CANCELED INVITE_DECLINED SPAM DELETED].freeze

  def complete!
    unpaid = transaction do
      closed = project_allocations.joins(:project).where(projects: { funding_rejected: [false, nil] }).order(:id)
        .filter_map do |pa|
          status = pa.payment_status
          [pa, status] if status.nil? || CLOSED_EXPENSE_STATUSES.include?(status)
        end
      closed.each do |pa, status|
        failure = pa.events.errors.where(event_type: %w[payout_failed payout_skipped]).order(:id).last
        pa.log_event('allocation_closed_unpaid', status: 'error', message: failure&.message,
          metadata: { amount_cents: pa.amount_cents, payment_status: status, last_failure_event_id: failure&.id })
      end
      closed = closed.map(&:first)
      update!(completed_at: Time.now)
      closed
    end
    fund.update_stats
    unpaid
  end

  def complete_payout_total_cents
    project_allocations.funded.sum(:amount_cents)
  end

  def complete_payout_projects_count
    project_allocations.funded.count
  end

  def completed_github_sponsored_projects_count
    project_allocations.funded.platform('github.com').count
  end

  def completed_open_collective_projects_count
    project_allocations.funded.platform('opencollective.com').count
  end

  def completed_other_projects_count
    project_allocations.funded.platform(FundingSource::APPROVED_PLATFORMS - %w[opencollective.com github.com]).count
  end

  def latest?
    fund.allocations.order(created_at: :desc).first == self
  end

  def calculate_funded_projects
    # TODO: Only calculate if the fund has over a certain amount of money
  
    projects = find_possible_projects
    return false if projects.empty?
  
    weights = (read_attribute(:weights) || default_weights).symbolize_keys
    minimum_allocation = read_attribute(:minimum_allocation) || default_minimum_allocation
  
    normalized_metrics, maxs = fetch_project_metrics(projects)
    scores, total_score = calculate_scores(normalized_metrics, weights)
  
    allocations, _, _ = total_score.zero? ? allocate_funds_evenly(scores) : allocate_funds_by_score(scores, total_score)
  
    distribute_leftover_funds(allocations, scores) unless total_score.zero?
  
    save_project_allocations(allocations, minimum_allocation, maxs, weights)
  end
  
  def fetch_project_metrics(projects)
    metrics = projects.map do |project|
      {
        project_id: project.id,
        downloads: project.downloads(fund.registry_name) || 0,
        dependent_repos: project.dependent_repos_count(fund.registry_name) || 0,
        dependent_packages: project.dependent_packages_count(fund.registry_name) || 0,
        funding_source_id: project.funding_source_id
      }
    end
  
    normalize_metrics_with_max_storage(metrics)
  end
  
  def calculate_scores(normalized_metrics, weights)
    total_score = 0
  
    scores = normalized_metrics.map do |metric|
      score = weights.sum { |metric_name, weight| metric[metric_name] * weight }
      total_score += score
      { project_id: metric[:project_id], score: score, funding_source_id: metric[:funding_source_id] }
    end
  
    # Sort to ensure deterministic allocation
    scores.sort_by! { |s| s[:project_id] }
  
    [scores, total_score]
  end
  
  def allocate_funds_evenly(scores)
    allocation_amount = total_cents / scores.size
  
    scores.map do |score|
      { project_id: score[:project_id], allocation: allocation_amount, score: score[:score], funding_source_id: score[:funding_source_id] }
    end
  end
  
  def max_allocation
    (max_allocation_percentage * total_cents).to_i
  end

  def allocate_funds_by_score(scores, total_score)
    allocations = []
    total_allocated = 0
    leftover_funds = 0
  
    scores.each do |score|
      allocation_amount = (score[:score] * total_cents) / total_score
      allocation_amount = (allocation_amount / 100) * 100 # Round to whole dollars
  
      # Cap allocation per project
      if allocation_amount > max_allocation
        leftover_funds += (allocation_amount - max_allocation)
        allocation_amount = max_allocation
      end
  
      total_allocated += allocation_amount
  
      if allocation_amount < default_minimum_allocation
        leftover_funds += allocation_amount
      else
        allocations << { project_id: score[:project_id], allocation: allocation_amount, score: score[:score], funding_source_id: score[:funding_source_id] }
      end
    end
  
    # Redistribute any leftover funds
    distribute_leftover_funds(allocations, scores) unless leftover_funds.zero?
  
    [allocations, total_allocated, leftover_funds]
  end
  
  def max_allocation_percentage
    read_attribute(:max_allocation_percentage) || 0.10 # Default to 10%
  end
  
  def distribute_leftover_funds(allocations, scores)
    total_allocated = allocations.sum { |a| a[:allocation] }
    leftover = total_cents - total_allocated
  
    return if leftover.zero?
  
    # Find projects that haven't been allocated anything yet
    allocated_project_ids = allocations.map { |a| a[:project_id] }
    unallocated_scores = scores.reject { |s| allocated_project_ids.include?(s[:project_id]) }
  
    # Sort by score to prioritize high-scoring projects
    unallocated_scores.sort_by! { |s| -s[:score] }
  
    new_allocations = []
  
    unallocated_scores.each do |score|
      break if leftover < default_minimum_allocation # Stop if not enough funds remain
  
      allocation_amount = ([leftover, default_minimum_allocation].min / 100) * 100 # Round to whole dollars
      leftover -= allocation_amount
  
      new_allocations << { project_id: score[:project_id], allocation: allocation_amount, score: score[:score], funding_source_id: score[:funding_source_id] }
    end
  
    # Add new allocations to existing ones
    allocations.concat(new_allocations)
  end
  
  def save_project_allocations(allocations, minimum_allocation, maxs, weights)
    # Only approved platforms can be paid through Open Source Collective; other projects get the email invite.
    approved_ids = FundingSource.approved.where(id: allocations.pluck(:funding_source_id).compact).pluck(:id).to_set
    allocations.each do |allocation|
      next if allocation[:allocation] < minimum_allocation

      ProjectAllocation.create!(
        project_id: allocation[:project_id],
        allocation_id: self.id,
        fund_id: fund.id,
        funding_source_id: (allocation[:funding_source_id] if approved_ids.include?(allocation[:funding_source_id])),
        amount_cents: allocation[:allocation],
        score: allocation[:score]
      )
    end
  
    update!(
      max_values: maxs,
      weights: weights,
      minimum_allocation_cents: minimum_allocation,
      funded_projects_count: project_allocations.count
    )
  end

  def normalize_metrics_with_max_storage(metrics)
    maxs = {}

    # Calculate and store the max values for each metric
    metrics.first.keys.each do |metric_name|
      next if metric_name == :project_id
      next if metric_name == :funding_source_id

      values = metrics.map { |m| m[metric_name] }
      maxs[metric_name] = values.max
    end

    # Normalize using zero as min and store the maxs
    normalized_metrics = metrics.map do |metric|
      normalized = metric.dup
      normalized.each do |metric_name, value|
        next if metric_name == :project_id
        next if metric_name == :funding_source_id

        max = maxs[metric_name]
        normalized[metric_name] = (value.to_f / max) if max > 0
      end
      normalized
    end

    # Return both the normalized metrics and the maxs
    return normalized_metrics, maxs
  end

  def default_minimum_allocation
    50_00 # cents
  end

  def default_weights
    {
      dependent_repos: 0.2,
      dependent_packages: 0.2,
      downloads: 0.2
    }
  end

  def total_allocated_cents
    return self[:total_allocated_cents] if has_attribute?(:total_allocated_cents)

    project_allocations.sum(:amount_cents)
  end

  def projects_count
    return self[:projects_count] if has_attribute?(:projects_count)

    projects.count
  end

  def funders_count
    funders.length
  end

  def find_possible_projects
    fund.possible_projects.active.with_license.includes(:funding_source)
  end

  def export_to_csv
    # TODO
  end

  def group_projects_by_funding_source_and_platform
    project_allocations.order('amount_cents desc').includes(:funding_source).with_approved_funding_source
                      .group_by { |pa| [pa.funding_source.platform, pa.funding_source] }
                       .transform_values { |pas| pas.sum(&:amount_cents) }
                       .sort_by { |platform, amount| -amount }
  end

  class PayoutIncomplete < StandardError; end

  # When funds:complete_allocations runs (app.json, UTC) and deletes unsubmitted expense drafts.
  CLOSE_DAY = 28
  CLOSE_HOUR = 12

  def self.next_close_after(time)
    close = time.in_time_zone.beginning_of_month.change(day: CLOSE_DAY, hour: CLOSE_HOUR)
    close > time ? close : close.next_month
  end

  def payout(export: nil)
    failures = []
    records = project_allocations.preload(:project, :funding_source).to_a
    if export
      planned_ids = export.pay_planned_groups!(self, records.index_by(&:id), failures)
      records.reject! { |pa| planned_ids.include?(pa.id) }
    end
    proxies, others = records.partition(&:is_proxy_collective?)
    others.each { |pa| isolate_payout([pa], failures) { pa.payout } }
    payout_proxy_collectives(proxies.reject(&:paid?).reject(&:funding_rejected?), skip_sponsors: export.present?, failures: failures)
    raise PayoutIncomplete, "Allocation #{id}: #{failures.join('; ')}" if failures.any?
  end

  # Records an unexpected error against the allocations and lets the run continue;
  # pending payout attempts still block any retry of a request that reached Open Collective.
  def isolate_payout(records, failures)
    return yield unless failures

    begin
      yield
    rescue StandardError => error
      record_payout_error(records, failures, error)
    end
  end

  def record_payout_error(records, failures, error)
    message = error.message.to_s
    message = message.gsub(ENV['OPENCOLLECTIVE_TOKEN'], '[FILTERED]') if ENV['OPENCOLLECTIVE_TOKEN'].present?
    records.each do |pa|
      pa.log_event('payout_failed', status: 'error', message: "#{error.class}: #{message.truncate(200)}", metadata: { error_class: error.class.name })
    end
    failures << "project allocations #{records.map(&:id).join(', ')} raised #{error.class}"
  end

  def payout_open_source_collectives
    project_allocations.select(&:is_osc_collective?).each(&:payout)
  end

  def payout_open_collectives
    project_allocations.select(&:is_non_osc_collective?).each(&:payout)
  end

  def payout_proxy_collectives(proxy_allocations = nil, skip_sponsors: false, failures: nil)
    proxy_allocations ||= project_allocations.includes(:funding_source, :project)
      .select(&:is_proxy_collective?)
      .reject(&:paid?)
      .reject(&:funding_rejected?)

    proxy_allocations.group_by(&:funding_source_id).each do |funding_source_id, allocations|
      isolate_payout(allocations, failures) { payout_proxy_group(allocations, skip_sponsors: skip_sponsors, failures: failures) }
    end
  end

  def payout_proxy_group(allocations, skip_sponsors:, failures:)
    funding_source = allocations.first.funding_source
    total_cents = allocations.sum(&:amount_cents)
    minimum_cents = funding_source.minimum_donation_ammount_cents

    if total_cents >= minimum_cents
      return if skip_sponsors && funding_source.platform == 'github.com'
      pay_proxy_group(allocations, total_cents)
    else
      # Still below minimum even after aggregating - fall back to email invites
      puts "  Aggregated total (#{total_cents} cents) still below minimum (#{minimum_cents} cents) for #{funding_source.url}"
      puts "  Falling back to email invites for #{allocations.length} projects"
      allocations.each do |pa|
        pa.log_event('payout_skipped', status: 'success', message: "Aggregated total below minimum, falling back to email", metadata: {
          funding_source_url: funding_source.url,
          individual_amount_cents: pa.amount_cents,
          aggregated_total_cents: total_cents,
          minimum_cents: minimum_cents
        })
        isolate_payout([pa], failures) { pa.payout_via_email_invite }
      end
    end
  end

  def pay_proxy_group(projects, total_cents, export: nil)
    expense = projects.first.send_aggregated_proxy_payout(projects, total_cents, verify_receipt: export.present?)
    return unless expense

    transaction do
      export.record_expense!(projects, expense) if export
      projects.each do |pa|
        pa.update!(paid_at: Time.current)
        pa.log_event('payout_completed', invitation_record: expense, message: "Sent via aggregated proxy collective: #{pa.funding_source.name}")
      end
    end
  rescue StandardError
    # A rolled-back receipt would otherwise stay on the in-memory export and be saved by the next group.
    export&.reload
    raise
  end

  def payout_invited
    project_allocations.select(&:is_invited?).each(&:payout)
  end

  def github_sponsored_projects_count
    funding_sources.select{|fs| fs.platform == 'github.com'}.length
  end

  def open_collective_projects_count
    funding_sources.select{|fs| fs.platform == 'opencollective.com'}.length
  end

  def other_projects_count
    funding_sources.approved.reject{|fs| ['opencollective.com', 'github.com'].include?(fs.platform) }.length
  end

  def invited_projects_count
    project_allocations.includes(:funding_source).select{|pa| pa.funding_source.blank?}.length
  end

  GITHUB_SPONSORS_CSV_HEADERS = ['Maintainer username', 'Sponsorship amount in USD'].freeze

  # GitHub Sponsors bulk uploads only accept whole dollar amounts
  def github_sponsors_csv_export
    CSV.generate do |csv|
      csv << GITHUB_SPONSORS_CSV_HEADERS

      grouped_allocations = project_allocations
        .select { |pa| pa.funding_source && pa.funding_source.platform == 'github.com' }
        .group_by { |pa| [pa.funding_source.name, pa.funding_source] }
        .transform_values { |pas| pas.sum { |pa| pa.amount_cents } }
        .select { |(_, fs), amount_cents| amount_cents >= fs.minimum_donation_ammount_cents }
        .sort_by { |_, amount_cents| -amount_cents }

      grouped_allocations.each do |(maintainer, _), amount_cents|
        csv << [maintainer, amount_cents / 100]
      end
    end
  end

  def total_github_sponsors_amount
    project_allocations.select { |pa| pa.funding_source&.platform == 'github.com' }.sum(&:amount_cents)
  end

  def self.total_github_sponsors_amount(allocations)
    allocations.flat_map(&:project_allocations).select { |pa| pa.funding_source&.platform == 'github.com' }.sum(&:amount_cents)
  end

  def self.github_sponsors_grouped_allocations(allocations)
    allocations.flat_map(&:project_allocations)
      .select { |pa| pa.funding_source&.platform == 'github.com' }
      .group_by { |pa| [pa.funding_source.name, pa.funding_source] }
      .transform_values { |pas| pas.sum(&:amount_cents) }
      .select { |(_, fs), amount_cents| amount_cents >= fs.minimum_donation_ammount_cents }
      .sort_by { |_, amount_cents| -amount_cents }
  end

  # GitHub Sponsors bulk uploads only accept whole dollar amounts
  def self.github_sponsors_csv_export(allocations)
    CSV.generate do |csv|
      csv << GITHUB_SPONSORS_CSV_HEADERS

      github_sponsors_grouped_allocations(allocations).each do |(maintainer, _), amount_cents|
        csv << [maintainer, amount_cents / 100]
      end
    end
  end

  GITHUB_SPONSORS_EXPORT_START = Date.new(2025, 5, 15)

  def self.github_sponsors_export_dates
    dates = []
    date = GITHUB_SPONSORS_EXPORT_START
    while date <= Date.today
      dates << date
      date = date >> 1
    end
    dates
  end

  def self.github_sponsors_csv_export_history
    CSV.generate do |csv|
      csv << ['Export date', 'Maintainer username', 'Sponsorship amount in USD']

      exports = GithubSponsorsExport.order(:payout_date).index_by(&:payout_date)
      (github_sponsors_export_dates | exports.keys).sort.each do |date|
        export = exports[date]
        if export&.csv_data
          CSV.parse(export.csv_data, headers: true).each { |row| csv << [date.iso8601, *row.fields] }
        elsif date < (exports.keys.first || Date.current) && date < Date.current
          github_sponsors_grouped_allocations(not_completed_as_of(date.end_of_day)).each do |(maintainer, _), amount_cents|
            csv << [date.iso8601, maintainer, amount_cents / 100]
          end
        end
      end
    end
  end

  def transaction_start_date
    "1st december 2024".to_date # temporary fix for the date issue
    # created_at - 1.month
  end

  def transaction_end_date
    created_at.end_of_month
  end

  def funder_names
    all_names = fund.transactions.donations.between(transaction_start_date, transaction_end_date).distinct.pluck(:account_name)
    return 'Funders' if all_names.empty?
    if all_names.length == 1
      all_names.first
    elsif all_names.length < 6
      all_names[0..-2].join(', ') + ' and ' + all_names.last
    else
      all_names[0..4].join(', ') + ' and ' + (all_names.length - 5).to_s + ' more'
    end
  end

  def funders
    fund.transactions.donations.between(transaction_start_date, transaction_end_date).map{|t| {name: t.account_name, slug: t.account, image_url: t.account_image_url, amount: t.amount}}
      .group_by { |t| t[:slug] }
      .map { |slug, txns| { slug: slug, name: txns.first[:name], image_url: txns.first[:image_url], amount: txns.sum { |t| t[:amount] } } }
      .sort_by { |f| -f[:amount] }
  end

  def decline_deadline
    created_at + 14.days
  end
  
  def send_invitations
    project_allocations.select{|pa| pa.funding_source.blank? || !pa.funding_source.approved? }.each do |pa|
      pa.send_invitation
    end
  end

  
end
