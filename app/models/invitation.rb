class Invitation < ApplicationRecord
  APPROVED_EXPENSE_STATUSES = %w[APPROVED PROCESSING SCHEDULED_FOR_PAYMENT PAID].freeze
  FINAL_EXPENSE_STATUSES = %w[PAID REJECTED CANCELED INVITE_DECLINED SPAM DELETED].freeze

  class SyncError < StandardError; end

  validates :token, presence: true, uniqueness: true

  belongs_to :project_allocation
  has_many :events, class_name: 'ProjectAllocationEvent'

  before_validation :generate_token, on: :create
  after_save :refresh_funded_allocations, if: -> { saved_changes.keys.intersect?(%w[status data deleted_at member_invitation_id project_allocation_id]) }
  after_destroy :refresh_funded_allocations

  scope :accepted, -> { where.not(accepted_at: nil) }
  scope :rejected, -> { where.not(rejected_at: nil) }
  scope :pending, -> { where(accepted_at: nil, rejected_at: nil) }
  scope :deleted, -> { where.not(deleted_at: nil) }
  scope :not_deleted, -> { where(deleted_at: nil) }
  scope :draft, -> { where(status: 'DRAFT') }

  def refresh_funded_allocations
    ids = [project_allocation_id, project_allocation_id_before_last_save].compact
    grouped_ids = Array(data&.dig('aggregated_allocation_ids')) + Array(data_before_last_save&.dig('aggregated_allocation_ids'))

    ProjectAllocation.where(id: ids).pluck(:id, :allocation_id).each do |owner_id, allocation_id|
      ProjectAllocation.where(allocation_id: allocation_id, id: [owner_id] + grouped_ids)
        .order(:id).each(&:refresh_funded!)
    end
  end

  # The local status can lag behind Open Collective, so refresh it before deleting a draft
  # a maintainer may already have submitted.
  # Returns the allocation ids of expired drafts that could not be confirmed and deleted,
  # so month-end close can hold those allocations instead of rolling them over unrecorded.
  def self.delete_expired
    unresolved = Set.new
    Invitation.draft.not_deleted.find_each do |invitation|
      next unless invitation.expired?
      invitation.delete_expense if invitation.sync&.success? && invitation.expired?
      invitation.reload
      unresolved << invitation.project_allocation.allocation_id if invitation.expired? && invitation.deleted_at.nil?
    rescue => e
      Rails.logger.error "Invitation #{invitation.id} delete_expense raised: #{e.class} #{e.message.to_s.truncate(200)}"
      unresolved << invitation.project_allocation&.allocation_id
    end
    unresolved.to_a.compact
  end

  def self.sync_open_expenses
    failed = []
    not_deleted.where.not(member_invitation_id: [nil, '']).find_each do |invitation|
      next if FINAL_EXPENSE_STATUSES.include?(invitation.status)
      failed << invitation.member_invitation_id unless invitation.sync&.success?
    rescue StandardError => error
      invitation.log_event('expense_sync_failed', status: 'error', message: "#{error.class}: #{error.message.to_s.truncate(200)}",
        metadata: { error_class: error.class.name })
      failed << invitation.member_invitation_id
    end
    raise SyncError, "Could not sync Open Collective expenses #{failed.join(', ')}" if failed.any?
  end

  def project
    project_allocation.project
  end

  def generate_token
    loop do
      self.token = SecureRandom.hex(16)
      break unless Invitation.exists?(token: token)
    end
  end

  def fund
    project_allocation.fund
  end

  def decline_deadline
    project_allocation.decline_deadline
  end

  def expired?
    status == 'DRAFT' && Time.zone.now > decline_deadline
  end

  def accept!
    return if expired?
    update!(accepted_at: Time.zone.now, rejected_at: nil)
    project_allocation.accept_funding!
  end

  def reject!
    return if expired?
    update!(rejected_at: Time.zone.now, accepted_at: nil)
    project_allocation.reject_funding!
  end

  def accepted?
    accepted_at.present?
  end

  def rejected?
    rejected_at.present?
  end

  def awaiting_payment?
    accepted? || %w[APPROVED PROCESSING SCHEDULED_FOR_PAYMENT].include?(status)
  end

  def declined?
    rejected? || %w[REJECTED INVITE_DECLINED CANCELED].include?(status)
  end

  def send_email
    return if email.blank?

    MaintainerMailer.invitation_email(
      email,
      project_allocation.project.to_s,
      project_allocation.funder_names,
      "$#{project_allocation.amount_cents / 100.0}",
      token,
      decline_deadline.strftime("%B %d, %Y"),
      fund
    ).deliver_now
    log_event('invitation_email_sent', metadata: { email: email })
  end

  def send_expense_invite_email
    return if email.blank?
    return if project_allocation.is_non_osc_collective?
    return if draft_key.blank?
    MaintainerMailer.expense_email(
      self,
      email,
      project_allocation.project.to_s,
      project_allocation.funder_names,
      "$#{project_allocation.amount_cents / 100.0}",
      token,
      decline_deadline.strftime("%B %d, %Y"),
      fund
    ).deliver_now
    log_event('expense_email_sent', metadata: { email: email })
  end

  def draft_key
    data['draftKey']
  end

  def html_url
    "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/#{ENV['OPENCOLLECTIVE_PARENT_SLUG']}/projects/#{project_allocation.fund.oc_project_slug}/expenses/#{member_invitation_id}"
  end

  def invite_url
    "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/#{ENV['OPENCOLLECTIVE_PARENT_SLUG']}/expenses/#{member_invitation_id}?key=#{draft_key}"
  end

  def sync_async
    SyncInviteWorker.perform_async(id)
  end

  def sync
    query = <<~GRAPHQL
      query($id: String!) {
        expense(id: $id) {
          id
          legacyId
          status
          description
          amount
          currency
          draft
          lockedFields
          payee {
            slug
            ... on Individual {
              id
              name
              email
            }
            ... on Organization {
              id
              name
            }
          }
          account {
            id
            slug
          }
        }
      }
    GRAPHQL

    variables = {
      id: member_invitation_id
    }

    payload = { query: query, variables: variables }.to_json
    start_time = Time.current

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    duration_ms = ((Time.current - start_time) * 1000).round
    unless response.success?
      return log_event('expense_sync_failed', status: 'error', message: OpenCollectiveApi.http_error(response))
    end
    response_body = JSON.parse(response.body)
    return log_event('expense_sync_failed', status: 'error', message: 'Response body is not a JSON object') unless response_body.is_a?(Hash)

    if response_body['errors'].present?
      return log_event('expense_sync_failed', status: 'error',
        message: response_body['errors'].pluck('message').join(', '),
        metadata: { duration_ms: duration_ms, errors: response_body['errors'] })
    end

    receipt = response_body.dig('data', 'expense')
    if receipt.nil? && response_body['data'].is_a?(Hash) && response_body['data'].key?('expense')
      if deleted_at.present?
        return events.successes.for_type('expense_deleted').order(:id).last ||
          log_event('expense_synced', metadata: { duration_ms: duration_ms, old_status: 'DELETED', new_status: 'DELETED' })
      end
      old_status = status
      update!(status: 'DELETED', deleted_at: Time.current)
      return log_event('expense_deleted', metadata: { duration_ms: duration_ms, old_status: old_status, source: 'open_collective' })
    end
    unless receipt && receipt['legacyId'].to_s == member_invitation_id.to_s && receipt['id'].present? && receipt['status'].present?
      return log_event('expense_sync_failed', status: 'error', message: 'Missing or mismatched expense receipt')
    end
    if block_given? && !yield(receipt)
      return log_event('expense_sync_failed', status: 'error', message: 'Expense details differ from the requested payout')
    end

    old_status = read_attribute(:status)
    update!(data: (data || {}).merge(receipt), status: receipt.fetch('status'))
    log_event('expense_synced', metadata: { duration_ms: duration_ms, old_status: old_status, new_status: status })
  rescue Faraday::Error, JSON::ParserError => e
    log_event('expense_sync_failed', status: 'error',
      message: "Expense sync failed (#{e.class.name})",
      metadata: { error_class: e.class.name })
  end

  def edit_expense(amount)
    query = <<~GRAPHQL
      mutation($expense: ExpenseUpdateInput!) {
        editExpense(expense: $expense) {
          id
          status
        }
      }
    GRAPHQL

    variables = {
      expense: {
        id: data['id'],
        items: [
          {
            amountV2: {
              valueInCents: amount,
              currency: 'USD'
            }
          }
        ]
      }
    }

    payload = { query: query, variables: variables }.to_json

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    response_body = JSON.parse(response.body)

    if response_body['errors']
      puts "Error: #{response_body['errors']}"
    else
      puts "Edited expense:"
      puts JSON.pretty_generate(response_body['data']['editExpense'])
    end
  end

  def delete_expense
    query = <<~GRAPHQL
      mutation($expense: ExpenseReferenceInput!) {
        deleteExpense(expense: $expense) {
          id
        }
      }
    GRAPHQL

    variables = {
      expense: { id: data['id'] }
    }

    payload = { query: query, variables: variables }.to_json
    start_time = Time.current

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    duration_ms = ((Time.current - start_time) * 1000).round
    response_body = JSON.parse(response.body)

    if response_body['errors']
      puts "Error: #{response_body['errors']}"
      log_event('expense_deleted', status: 'error',
        message: response_body['errors'].map { |e| e['message'] }.join(', '),
        metadata: { duration_ms: duration_ms, errors: response_body['errors'] })
    else
      puts "Deleted expense:"
      puts JSON.pretty_generate(response_body['data']['deleteExpense'])
      update!(status: 'DELETED', deleted_at: Time.zone.now)
      log_event('expense_deleted', metadata: { duration_ms: duration_ms })
    end
  rescue Faraday::Error, JSON::ParserError => e
    log_event('expense_deleted', status: 'error',
      message: "#{e.class}: #{e.message.to_s.truncate(200)}",
      metadata: { error_class: e.class.name })
  end

  def approve_expense
    query = <<~GRAPHQL
      mutation($expense: ExpenseReferenceInput!, $action: ExpenseProcessAction!) {
        processExpense(expense: $expense, action: $action) {
          id
          status
        }
      }
    GRAPHQL

    variables = {
      expense: {
        id: data['id']
      },
      action: "APPROVE"
    }

    payload = { query: query, variables: variables }.to_json
    start_time = Time.current

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    duration_ms = ((Time.current - start_time) * 1000).round
    unless response.success?
      log_event('expense_approved', status: 'error', message: OpenCollectiveApi.http_error(response))
      return false
    end

    response_body = JSON.parse(response.body)
    confirmation = response_body.dig('data', 'processExpense') || {}
    new_status = confirmation['status']
    errors = response_body['errors']
    if errors.present? || !APPROVED_EXPENSE_STATUSES.include?(new_status) || confirmation['id'].blank? || confirmation['id'] != data['id']
      message = errors&.pluck('message')&.join(', ').presence || "Unconfirmed approval (status #{new_status.inspect})"
      log_event('expense_approved', status: 'error', message: message, metadata: { duration_ms: duration_ms })
      return false
    end

    update!(status: new_status, data: data.merge('status' => new_status))
    log_event('expense_approved', metadata: { duration_ms: duration_ms, new_status: new_status })
    true
  rescue Faraday::Error, JSON::ParserError => e
    log_event('expense_approved', status: 'error', message: "Approval request failed (#{e.class.name})")
    false
  end

  def unapprove_expense
    query = <<~GRAPHQL
      mutation($expense: ExpenseReferenceInput!, $action: ExpenseProcessAction!) {
        processExpense(expense: $expense, action: $action) {
          id
          status
        }
      }
    GRAPHQL

    variables = {
      expense: {
        id: data['id']
      },
      action: "UNAPPROVE"
    }

    payload = { query: query, variables: variables }.to_json
    start_time = Time.current

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )

    duration_ms = ((Time.current - start_time) * 1000).round
    response_body = JSON.parse(response.body)

    if response_body['errors']
      puts "Error: #{response_body['errors']}"
      log_event('expense_unapproved', status: 'error',
        message: response_body['errors'].map { |e| e['message'] }.join(', '),
        metadata: { duration_ms: duration_ms, errors: response_body['errors'] })
    else
      puts "Unapproved expense:"
      puts JSON.pretty_generate(response_body['data']['processExpense'])
      new_status = response_body['data']['processExpense']['status']
      update!(status: new_status, data: data.merge('status' => new_status))
      log_event('expense_unapproved', metadata: { duration_ms: duration_ms, new_status: new_status })
    end
  rescue Faraday::Error => e
    log_event('expense_unapproved', status: 'error',
      message: "Network error: #{e.message}",
      metadata: { error_class: e.class.name })
  end

  def status
    return 'DELETED' if deleted_at.present?

    # Older expense creation stored DRAFT regardless of the API status.
    return self[:status] if self[:status].present? && self[:status] != 'DRAFT'

    data&.dig('status').presence || self[:status]
  end

  def legacy_order_id
    return nil if data.blank?
    data['legacyId']
  end

  def log_event(event_type, status: 'success', message: nil, metadata: {})
    ProjectAllocationEvent.create!(
      project_allocation: project_allocation,
      fund_id: project_allocation.fund_id,
      allocation_id: project_allocation.allocation_id,
      invitation: self,
      event_type: event_type,
      status: status,
      message: message,
      metadata: metadata
    )
  end
end
