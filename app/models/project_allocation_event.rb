class ProjectAllocationEvent < ApplicationRecord
  belongs_to :project_allocation
  belongs_to :fund
  belongs_to :allocation
  belongs_to :invitation, optional: true

  after_save :refresh_transfer_funding, if: -> { [event_type, event_type_before_last_save].include?('payout_osc_collective') }
  after_destroy :refresh_transfer_funding, if: -> { event_type == 'payout_osc_collective' }

  def refresh_transfer_funding
    ProjectAllocation.where(id: [project_allocation_id, project_allocation_id_before_last_save].compact).order(:id).each(&:refresh_payment_evidence)
  end

  validates :event_type, presence: true
  validates :status, inclusion: { in: %w[success error pending], allow_nil: true }

  scope :errors, -> { where(status: 'error') }
  scope :successes, -> { where(status: 'success') }
  scope :for_type, ->(type) { where(event_type: type) }
  scope :recent, -> { order(created_at: :desc) }
  scope :for_fund, ->(fund) { where(fund: fund) }
  scope :for_allocation, ->(allocation) { where(allocation: allocation) }

  ALLOCATION_EVENTS = %w[
    allocation_created
    funding_source_assigned
    funding_source_cleared
    payout_started
    payout_osc_collective
    payout_non_osc_collective
    payout_proxy_collective
    proxy_expense_attempt
    payout_attempt
    payout_reconciled
    allocation_closed_unpaid
    payout_expense_invite
    payout_completed
    payout_failed
    payout_skipped
    funding_rejected
    funding_accepted
  ].freeze

  INVITATION_EVENTS = %w[
    invitation_contact_unresolved
    invitation_created
    invitation_email_sent
    invitation_accepted
    invitation_rejected
    expense_created
    expense_email_sent
    expense_email_failed
    expense_approved
    expense_unapproved
    expense_deleted
    expense_synced
    expense_sync_failed
  ].freeze

  ALL_EVENTS = (ALLOCATION_EVENTS + INVITATION_EVENTS).freeze

  ATTEMPT_EVENTS = %w[proxy_expense_attempt payout_attempt].freeze

  # One word with no hyphens, commas or spaces, so Open Collective's expense search
  # compares it against the stored reference.
  def self.new_payout_reference(kind)
    "funds_#{kind}_#{SecureRandom.hex(8)}"
  end

  # Attempts recorded before references were stored used the attempt id.
  def payout_reference
    metadata&.dig('reference') || "funds-proxy-#{id}"
  end

  def legacy_payout_reference?
    metadata&.dig('reference').blank?
  end

  def success?
    status == 'success'
  end

  def error?
    status == 'error'
  end

  def pending?
    status == 'pending'
  end

  def project
    project_allocation.project
  end
end
