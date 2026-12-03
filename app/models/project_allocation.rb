class ProjectAllocation < ApplicationRecord
  EXPENSE_TITLE_MAX_BYTES = 255

  include OpenCollectiveApi

  belongs_to :project
  belongs_to :allocation
  belongs_to :fund
  belongs_to :funding_source, optional: true
  has_one :invitation, -> { order(Arel.sql("NULLIF(invitations.member_invitation_id, '') IS NULL"), id: :desc) }
  has_many :events, class_name: 'ProjectAllocationEvent'

  after_save :refresh_payment_evidence, if: -> { saved_changes.keys.intersect?(%w[id paid_at allocation_id funding_source_id amount_cents fund_id]) }
  after_destroy :refresh_payment_evidence

  scope :with_funding_source, -> { where.not(funding_source_id: nil) }
  scope :with_approved_funding_source, -> { joins(:funding_source).where(funding_sources: { platform: FundingSource::APPROVED_PLATFORMS }) }
  scope :without_funding_source, -> { where(funding_source_id: nil) }
  
  scope :paid, -> { where.not(paid_at: nil) }
  scope :unpaid, -> { where(paid_at: nil) }

  scope :funded, -> { funding_not_rejected.where(funded: true) }

  scope :platform, ->(platform) { joins(:funding_source).where(funding_sources: { platform: platform }) }
  scope :not_platform, ->(platform) { joins(:funding_source).where.not(funding_sources: { platform: platform }) }

  scope :funding_not_rejected, -> { joins(:project).where(projects: { funding_rejected: false }) }

  scope :expense_invites, -> { without_funding_source.funding_not_rejected }
  scope :proxy_collectives, -> { with_approved_funding_source.funding_not_rejected.not_platform('opencollective.com') }

  def refresh_payment_evidence
    groups = [[fund_id, amount_cents, paid_at], [fund_id_before_last_save, amount_cents_before_last_save, paid_at_before_last_save]]
    groups.uniq.each do |fund, cents, time|
      next unless time && time < LegacyTransfer::AUDIT_START
      ProjectAllocation.where(fund_id: fund, amount_cents: cents, paid_at: time.utc.all_day)
        .where.not(id: id).order(:id).each(&:refresh_funded!)
    end
    refresh_funded! unless destroyed?
  end

  def refresh_funded!
    with_lock do
      confirmed = Invitation::APPROVED_EXPENSE_STATUSES.include?(payment_status)
      update_column(:funded, confirmed) unless funded? == confirmed
    end
  end

  def allocation_invitation
    Invitation.joins(:project_allocation)
      .where(project_allocations: { allocation_id: allocation_id })
      .where("invitations.project_allocation_id = :id OR (invitations.data->'aggregated_allocation_ids')::jsonb @> jsonb_build_array(CAST(:id AS bigint))", id: id)
      .order(Arel.sql("NULLIF(invitations.member_invitation_id, '') IS NULL"), id: :desc)
      .first
  end

  def self.update_funding_sources
    ProjectAllocation.without_funding_source.find_each(&:update_funding_source)
  end

  def update_funding_source
    return if Time.now > allocation_payout_date
    return if project.funding_rejected?
    if project.funding_source && project.funding_source.approved?
      self.funding_source_id = project.funding_source_id
    else
      self.funding_source_id = nil
    end
    save if changed?
  end

  def approved_funding_source?
    funding_source && funding_source.approved?
  end

  def minimum_funding_source_amount_met?
    funding_source && funding_source.minimum_donation_ammount_cents <= amount_cents
  end

  def is_osc_collective?
    funding_source && funding_source.platform == 'opencollective.com' && funding_source.host == 'opensource'
  end

  def is_non_osc_collective?
    funding_source && funding_source.platform == 'opencollective.com' && funding_source.host != 'opensource'
  end

  def is_proxy_collective?
    funding_source && funding_source.approved? && funding_source.platform != 'opencollective.com'
  end

  def is_invited?
    invitation.present?
  end

  def collective_slug
    funding_source.platform == 'opencollective.com' ? funding_source.name : nil
  end

  def contact_email
    project.contact_email(recipient_url: funding_source&.url.presence || project.contact_recipient_url)
  end

  def payout_method_name
    return "Funding Rejected" if funding_rejected?

    if is_osc_collective?
      "Open Source Collective: #{funding_source.name}"
    elsif is_non_osc_collective?
      "Open Collective (non-OSC): #{funding_source.name} (#{funding_source.host})"
    elsif approved_funding_source?
      funding_source.url
    elsif project && contact_email.present?
      "Email invite: #{contact_email}"
    else
      "No valid payout method"
    end
  end

  def paid?
    paid_at.present?
  end

  def payout
    return if funding_rejected?
    return if paid?

    return if !is_proxy_collective? && blocked_by_pending_attempt?

    log_event('payout_started', metadata: { payout_method: payout_method_name, amount_cents: amount_cents })

    if is_osc_collective?
      puts "  Sending to OSC collective: #{funding_source.name}"
      result = send_to_osc_collective(collective_slug, amount_cents)
      if result
        log_event('payout_completed', message: "Sent to OSC collective: #{funding_source.name}")
      else
        log_event('payout_failed', status: 'error', message: "Failed to send to OSC collective: #{funding_source.name}")
      end
    elsif is_non_osc_collective?
      puts "  Sending to non-OSC collective: #{funding_source.name}"
      result = send_draft_expense_invitation_to_collective(collective_slug, amount_cents, non_osc_collective_expense_invite_description)
      if result
        log_event('payout_completed', message: "Sent to non-OSC collective: #{funding_source.name}")
      else
        log_event('payout_failed', status: 'error', message: "Failed to send to non-OSC collective: #{funding_source.name}")
      end
    elsif approved_funding_source? && minimum_funding_source_amount_met?
      puts "  Sending to approved funding source: #{funding_source.url}"
      expense = approved_proxy_expense([self], amount_cents) do |vendor, reference|
        send_expense_to_vendor(vendor, amount_cents, reference)
      end
      if expense
        update!(paid_at: Time.current)
        log_event('payout_completed', invitation_record: expense, message: "Sent via proxy expense #{expense.member_invitation_id}")
      end
    elsif approved_funding_source? && !minimum_funding_source_amount_met?
      # Amount below funding source minimum - fall back to email invite
      puts "  Amount below funding source minimum for #{funding_source.url}, falling back to email invite"
      log_event('payout_below_minimum', status: 'success', message: "Amount below funding source minimum, attempting email fallback", metadata: {
        funding_source_url: funding_source.url,
        amount_cents: amount_cents,
        minimum_cents: funding_source.minimum_donation_ammount_cents
      })
      payout_via_email_invite
    elsif project && contact_email.present?
      puts "  Sending expense invite: #{contact_email}"
      result = send_expense_invite
      if result.is_a?(Hash) && result[:skipped]
        log_event('payout_skipped', status: 'success', message: "Skipped expense invite: #{result[:skipped]}", metadata: result)
      elsif result
        log_event('payout_completed', message: "Sent expense invite to: #{contact_email}")
      else
        log_event('payout_failed', status: 'error', message: "Failed to send expense invite to: #{contact_email}")
      end
    else
      puts "  No valid payout method found for #{project.to_s}"
      log_event('payout_skipped', status: 'error', message: "No valid payout method found")
    end
  end

  def payout_via_email_invite
    return if funding_rejected?
    return if paid?

    return if blocked_by_pending_attempt?

    unless project && contact_email.present?
      puts "  No contact email for #{project.to_s}, cannot fall back to email invite"
      log_event('payout_skipped', status: 'error', message: "No contact email for email fallback")
      return
    end

    puts "  Sending expense invite (fallback): #{contact_email}"
    result = send_expense_invite_fallback
    if result.is_a?(Hash) && result[:skipped]
      log_event('payout_skipped', status: 'success', message: "Skipped expense invite fallback: #{result[:skipped]}", metadata: result)
    elsif result
      log_event('payout_completed', message: "Sent expense invite (fallback) to: #{contact_email}")
    else
      log_event('payout_failed', status: 'error', message: "Failed to send expense invite fallback to: #{contact_email}")
    end
  end

  def send_expense_invite_fallback
    # Like send_expense_invite but allows fallback when funding source is approved but below minimum
    return { skipped: 'funding_rejected' } if funding_rejected?
    return { skipped: 'no_contact_email' } unless contact_email.present?
    return { skipped: 'invitation_already_sent', invitation_id: invitation.member_invitation_id } if invitation.present? && invitation.member_invitation_id.present?
    return { skipped: 'already_paid' } if paid?

    query = <<~GRAPHQL
      mutation($expense: ExpenseInviteDraftInput!, $account: AccountReferenceInput!) {
        draftExpenseAndInviteUser(expense: $expense, account: $account, skipInvite: true, lockedFields: [AMOUNT, DESCRIPTION, TYPE, PAYEE]) {
          id
          legacyId
          draft
          lockedFields
          account {
            id
            slug
          }
          payee {
            ... on Individual {
              id
              email
            }
            ... on Organization {
              id
            }
          }
          status
          draftKey
        }
      }
    GRAPHQL

    variables = {
      expense: {
        description: email_invite_expense_title,
        currency: "USD",
        type: "INVOICE",
        payee: {
          name: "#{project.to_s} maintainer",
          email: contact_email
        },
        items: [
          {
            description: expense_invite_item_title,
            longDescription: expense_invite_description,
            amount: amount_cents,
            currency: "USD"
          }
        ]
      },
      account: {
        slug: fund.oc_project_slug
      }
    }

    with_payout_attempt('invite', contact_email) do |reference|
      variables[:expense][:reference] = reference
      response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_expense_invite_fallback')
      data = response_body&.dig('data', 'draftExpenseAndInviteUser')
      next unless expense_receipt?(data, draft_key: true)

      puts "Expense draft created successfully (fallback):"
      puts JSON.pretty_generate(data)
      inv = record_expense_invitation(data)
      log_event('expense_created', invitation_record: inv, metadata: { legacy_id: data['legacyId'], fallback: true, reference: reference })
      inv
    end
  end

  # Email invites skip Open Collective's invite, so the draft key is the only way the maintainer reaches the draft.
  def expense_receipt?(data, draft_key: false)
    data.is_a?(Hash) && data['id'].present? && data['legacyId'].present? && data['status'].present? &&
      (!draft_key || data['draftKey'].present?)
  end

  def send_aggregated_proxy_payout(allocations, total_cents, verify_receipt: false)
    return if funding_rejected?

    approved_proxy_expense(allocations, total_cents, verify_receipt: verify_receipt) do |vendor, reference|
      project_names = allocations.map { |pa| pa.project.name }.join(', ')
      description = "Aggregated ecosystem allocation for #{project_names} on #{vendor.website} from #{fund.name}"
      send_aggregated_expense_to_vendor(vendor, total_cents, description, allocations, reference)
    end
  end

  def approved_proxy_expense(allocations, total_cents, verify_receipt: false)
    ids = allocations.map(&:id).sort
    vendor = funding_source.with_lock { find_or_create_proxy_collective(funding_source.url) }
    raise ProxyCollective::PayoutError, 'Could not create payout vendor' unless vendor

    existing, attempt = reserve_proxy_expense(ids, vendor, total_cents)
    expense = existing
    if attempt
      reference = attempt.payout_reference
      begin
        expense = yield vendor, reference
      rescue ActiveRecord::RecordInvalid => e
        raise ProxyCollective::PayoutError, "Could not save #{e.record.class.name} for expense reference #{reference}"
      end
      raise ProxyCollective::PayoutError, "Missing expense receipt. Reconcile #{reference} before retrying" unless expense
      attempt.update!(status: 'success', invitation: expense)
    end

    failure = expense.with_lock do
      verify = lambda do |receipt|
        receipt['amount'] == total_cents && receipt['currency'] == 'USD' &&
          receipt.dig('payee', 'slug') == vendor.slug && receipt.dig('account', 'slug') == fund.oc_project_slug
      end
      if existing
        next "Could not verify vendor expense #{expense.member_invitation_id}" unless expense.sync(&verify)&.success?
      elsif verify_receipt && !verify.call(expense.data)
        next "Could not verify vendor expense #{expense.member_invitation_id}"
      end
      next if Invitation::APPROVED_EXPENSE_STATUSES.include?(expense.status)
      if %w[DRAFT PENDING].include?(expense.status)
        vendor.ensure_payout_method! if existing
        next if expense.approve_expense
        next expense.events.errors.for_type('expense_approved').last.message
      end
      "Approval unconfirmed for expense #{expense.member_invitation_id} (#{expense.status})"
    end
    raise ProxyCollective::PayoutError, failure if failure
    expense
  rescue ProxyCollective::PayoutError, Faraday::Error, JSON::ParserError => e
    message = e.is_a?(ProxyCollective::PayoutError) ? e.message : "Vendor payout request failed (#{e.class.name})"
    allocations.each { |pa| pa.log_event('payout_failed', status: 'error', message: message, invitation_record: expense) }
    nil
  end

  def reserve_proxy_expense(ids, vendor, total_cents)
    allocation.with_lock do
      pending = pending_payout_attempt(ids)
      raise ProxyCollective::PayoutError, "Reconcile expense reference #{pending.payout_reference} before retrying" if pending

      receipt = existing_proxy_expense(ids)
      next [receipt, nil] if receipt

      vendor.ensure_payout_method!
      [nil, log_event('proxy_expense_attempt', status: 'pending',
        metadata: { allocation_ids: ids, vendor_slug: vendor.slug, amount_cents: total_cents,
          reference: ProjectAllocationEvent.new_payout_reference('proxy') })]
    end
  end

  def blocked_by_pending_attempt?
    pending = pending_payout_attempt([id])
    return false unless pending

    log_event('payout_failed', status: 'error', message: "Reconcile expense reference #{pending.payout_reference} before retrying")
    true
  end

  def pending_payout_attempt(ids)
    ProjectAllocationEvent.where(allocation_id: allocation_id, event_type: ProjectAllocationEvent::ATTEMPT_EVENTS, status: 'pending')
      .where(<<~SQL, ids.map(&:to_s)).first
        EXISTS (SELECT 1 FROM json_array_elements_text(metadata->'allocation_ids') AS member(id) WHERE member.id IN (?))
      SQL
  end

  # Records intent before a payout mutation; the attempt stays pending, blocking retries,
  # until a verified receipt comes back or the reference is reconciled against Open Collective.
  def with_payout_attempt(kind, target)
    attempt = allocation.with_lock do
      if (pending = pending_payout_attempt([id]))
        log_event('payout_failed', status: 'error', message: "Reconcile expense reference #{pending.payout_reference} before retrying")
        next
      end
      next if ProjectAllocation.where(id: id).where.not(paid_at: nil).exists?

      log_event('payout_attempt', status: 'pending',
        metadata: { kind: kind, allocation_ids: [id], amount_cents: amount_cents, target: target,
          reference: ProjectAllocationEvent.new_payout_reference(kind) })
    end
    return unless attempt

    begin
      receipt = yield attempt.payout_reference
      if receipt
        receipt_id = receipt.is_a?(Invitation) ? receipt.member_invitation_id : receipt.dig('order', 'id')
        # Closing the attempt and marking the allocation paid commit together, so a crash
        # between them leaves the attempt pending instead of allowing a second request.
        ProjectAllocation.transaction do
          attempt.update!(status: 'success', invitation: (receipt if receipt.is_a?(Invitation)),
            metadata: attempt.metadata.merge('receipt_id' => receipt_id))
          update!(paid_at: Time.current)
        end
      end
      receipt
    rescue ActiveRecord::RecordInvalid => e
      log_event('payout_failed', status: 'error', message: "Could not save #{e.record.class.name} for expense reference #{attempt.payout_reference}. Reconcile before retrying")
      nil
    end
  end

  def existing_proxy_expense(ids)
    matches = Invitation.joins(:project_allocation).where(project_allocations: { allocation_id: allocation_id })
      .where.not(member_invitation_id: [nil, '']).where(<<~SQL, ids: ids, text_ids: ids.map(&:to_s)).limit(2).to_a
        invitations.project_allocation_id IN (:ids) OR EXISTS (
          SELECT 1 FROM json_array_elements_text(invitations.data->'aggregated_allocation_ids') AS member(id)
          WHERE member.id IN (:text_ids)
        )
      SQL
    return if matches.empty?

    expense = matches.first
    members = expense.data&.dig('aggregated_allocation_ids') || [expense.project_allocation_id]
    if matches.one? && members.sort == ids
      raise ProxyCollective::PayoutError, "Reconcile deleted Open Collective expense #{expense.member_invitation_id}" if expense.deleted_at
      return expense
    end

    raise ProxyCollective::PayoutError, "Check overlapping Open Collective expenses #{matches.map(&:member_invitation_id).join(', ')}"
  end

  def send_aggregated_expense_to_vendor(vendor, amount_cents, description, allocations, reference)
    return if funding_rejected?
    return if paid?

    project_names = allocations.map { |pa| pa.project.name }.join(', ')

    query = <<-GQL
      mutation(
        $account: AccountReferenceInput!,
        $expense: ExpenseCreateInput!,
      ) {
        createExpense(
          account: $account,
          expense: $expense,
        ) {
          id
          status
          draftKey
          amount
          currency
          description
          legacyId
          account { slug }
          payee { name slug }
        }
      }
    GQL

    variables = {
      account: { slug: fund.oc_project_slug },
      expense: {
        description: "#{fund.name} Ecosystem Funds Sponsorship for #{project_names}".truncate_bytes(EXPENSE_TITLE_MAX_BYTES),
        longDescription: description,
        currency: "USD",
        type: "INVOICE",
        items: [{ amount: amount_cents, description: description }],
        payee: {
          slug: vendor.slug
        },
        reference: reference,
        payoutMethod: { type: "ACCOUNT_BALANCE" },
        tags: [vendor.platform, "ecosystem-fund", "aggregated"],
        accountingCategory: { id: "3vjrkx5l-mnv904qj-jmq8bwa7-zdygoe3d" }
      }
    }

    response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_aggregated_proxy_collective')
    return nil unless response_body

    data = response_body.dig('data', 'createExpense')
    return unless data.is_a?(Hash) && data['id'].present? && data['legacyId'].present? && data['status'].present?
    puts "Aggregated expense created successfully:"
    puts JSON.pretty_generate(data)

    inv = record_expense_invitation(data.merge('aggregated_allocation_ids' => allocations.map(&:id)))
    log_event('expense_created', invitation_record: inv, metadata: { legacy_id: data['legacyId'], vendor_slug: vendor.slug, aggregated: true, allocation_ids: allocations.map(&:id) })
    inv
  end

  def proxy_collective_expense_invite_description(proxy_collective)
    "Ecosystem allocation for #{project.to_s} on #{proxy_collective.website} from #{fund.name}"
  end

  def non_osc_collective_expense_invite_description
    <<~DESCRIPTION
      You are receiving this message because we are offering a donation for your work within the #{fund.name} open source ecosystem. A technical limitation with the Open Collective platform requires that we make donations like this (i.e. between legal entities) using the expense workflow.
  
      To complete the donation we need some further information from you. Please complete the following form in order for our team to process your payment promptly.
  
      For more information, please visit our FAQ at https://funds.ecosyste.ms/faq.

      If you have any questions or need assistance, please contact us at support@ecosyste.ms.
  
      Thank you for your continued contributions to the #{fund.name} open source community!
    DESCRIPTION
  end

  def expense_invite_description
    if invitation.present? && invitation.accepted?
      <<~DESCRIPTION
        You are receiving this message because you confirmed you are happy to accept a donation for your work within the #{fund.name} open source ecosystem.
  
        To complete the donation we need some further information from you. Please complete the linked form in order for our team to process your payment promptly.
  
        For more information, please visit our FAQ at https://funds.ecosyste.ms/faq.

        If you have any questions or need assistance, please contact us at support@ecosyste.ms.
  
        Thank you for your incredible contributions to the #{fund.name} open source community!
      DESCRIPTION
    else
      <<~DESCRIPTION
        You are receiving this message because we have not yet received a response regarding a donation for your work within the #{fund.name} open source ecosystem.
  
        If you wish to accept this donation, please complete the linked form in order for our team to process your payment promptly.
  
        For more information, please visit our FAQ at https://funds.ecosyste.ms/faq.

        If you have any questions or need assistance, please contact us at support@ecosyste.ms.
  
        Thank you for your contributions to the #{fund.name} open source community!
      DESCRIPTION
    end
  end

  def send_expense_invite
    return { skipped: 'funding_rejected' } if funding_rejected?
    return { skipped: 'has_approved_funding_source' } if approved_funding_source?
    return { skipped: 'no_contact_email' } unless contact_email.present?
    return { skipped: 'invitation_already_sent', invitation_id: invitation.member_invitation_id } if invitation.present? && invitation.member_invitation_id.present?
    return { skipped: 'already_paid' } if paid?

    query = <<~GRAPHQL
      mutation($expense: ExpenseInviteDraftInput!, $account: AccountReferenceInput!) {
        draftExpenseAndInviteUser(expense: $expense, account: $account, skipInvite: true, lockedFields: [AMOUNT, DESCRIPTION, TYPE, PAYEE]) {
          id
          legacyId
          draft
          lockedFields
          account {
            id
            slug
          }
          payee {
            ... on Individual {
              id
              email
            }
            ... on Organization {
              id
            }
          }
          status
          draftKey
        }
      }
    GRAPHQL

    variables = {
      expense: {
        description: email_invite_expense_title,
        currency: "USD",
        type: "INVOICE",
        payee: {
          name: "#{project.to_s} maintainer",
          email: contact_email
        },
        items: [
          {
            description: expense_invite_item_title,
            longDescription: expense_invite_description,
            amount: amount_cents,
            currency: "USD"
          }
        ]
      },
      account: {
        slug: fund.oc_project_slug
      }
    }

    with_payout_attempt('invite', contact_email) do |reference|
      variables[:expense][:reference] = reference
      response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_expense_invite')
      data = response_body&.dig('data', 'draftExpenseAndInviteUser')
      next unless expense_receipt?(data, draft_key: true)

      puts "Expense draft created successfully:"
      puts JSON.pretty_generate(data)
      inv = record_expense_invitation(data)
      log_event('expense_created', invitation_record: inv, metadata: { legacy_id: data['legacyId'], reference: reference })
      inv
    end
  end

  def send_to_osc_collective(collective_slug, amount_cents)
    return if funding_rejected?

    query = <<-GQL
      mutation(
        $fromAccount: AccountReferenceInput!,
        $toAccount: AccountReferenceInput!,
        $amount: AmountInput!,
        $frequency: ContributionFrequency!,
        $isBalanceTransfer: Boolean!,
        $customData: JSON
      ) {
        createOrder(order: {
          fromAccount: $fromAccount,
          toAccount: $toAccount,
          amount: $amount,
          frequency: $frequency,
          isBalanceTransfer: $isBalanceTransfer,
          customData: $customData
        }) {
          order {
            id
            status
            amount {
              value
              currency
            }
          }
        }
      }
    GQL

    variables = {
      fromAccount: { slug: fund.oc_project_slug },
      toAccount: { slug: collective_slug },
      amount: { currency: "USD", valueInCents: amount_cents },
      frequency: "ONETIME",
      isBalanceTransfer: true
    }

    with_payout_attempt('osc', collective_slug) do |reference|
      variables[:customData] = { reference: reference }
      response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_osc_collective')
      receipt = response_body&.dig('data', 'createOrder')
      order = receipt&.dig('order')
      next unless order.is_a?(Hash) && order['id'].present? && order['status'] == 'PAID' &&
        order.dig('amount', 'currency') == 'USD' && order.dig('amount', 'value').to_d * 100 == amount_cents

      puts "Order created successfully:"
      puts JSON.pretty_generate(receipt)
      receipt
    end
  end

  def email_invite_expense_title
    "#{fund.name} Ecosystem allocation for #{project}".truncate_bytes(EXPENSE_TITLE_MAX_BYTES)
  end

  def expense_invite_title
    expense_invite_item_title.truncate_bytes(EXPENSE_TITLE_MAX_BYTES)
  end

  def expense_invite_item_title
    "#{fund.name} Ecosystem Funds Sponsorship Invitation for #{project.name}"
  end

  def send_draft_expense_invitation_to_collective(collective_slug, amount_cents, description)
    return if funding_rejected?
    return if paid?

    query = <<-GQL
      mutation(
        $account: AccountReferenceInput!,
        $expense: ExpenseInviteDraftInput!
      ) {
        draftExpenseAndInviteUser(
          account: $account,
          expense: $expense,
          lockedFields: [AMOUNT],
          skipInvite: false
        ) {
          id
          status
          draftKey
          amount
          currency
          description
          legacyId
          payee {
            ... on Collective {
              slug
            }
          }
        }
      }
    GQL

    variables = {
      account: { slug: fund.oc_project_slug },
      expense: {
        description: expense_invite_title,
        longDescription: description,
        currency: "USD",
        type: "INVOICE",
        items: [{ amount: amount_cents, description: description }],
        payee: {
          slug: collective_slug,
          isInvite: true
        },
        payoutMethod: {
          data: {},
          isSaved: false
        }
      }
    }

    with_payout_attempt('collective', collective_slug) do |reference|
      variables[:expense][:reference] = reference
      response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_non_osc_collective')
      data = response_body&.dig('data', 'draftExpenseAndInviteUser')
      next unless expense_receipt?(data)

      puts "Draft expense created successfully and invitation sent:"
      puts JSON.pretty_generate(data)
      inv = record_expense_invitation(data)
      log_event('expense_created', invitation_record: inv, metadata: { legacy_id: data['legacyId'], reference: reference })
      inv
    end
  end

  def send_expense_to_vendor(vendor, amount_cents, reference)
    return if funding_rejected?
    return if paid?

    description = proxy_collective_expense_invite_description(vendor)

    query = <<-GQL
      mutation(
        $account: AccountReferenceInput!,
        $expense: ExpenseCreateInput!,
      ) {
        createExpense(
          account: $account,
          expense: $expense,
        ) {
          id
          status
          draftKey
          amount
          currency
          description
          legacyId
          payee {
            ... on Collective {
              slug
            }
          }
        }
      }
    GQL

    variables = {
      account: { slug: fund.oc_project_slug },
      expense: {
        reference: reference,
        description: expense_invite_title,
        longDescription: description,
        currency: "USD",
        type: "INVOICE",
        items: [{ amount: amount_cents, description: description }],
        payee: {
          slug: vendor.slug
        },
        payoutMethod: { type: "ACCOUNT_BALANCE" },
        tags: [vendor.platform, "ecosystem-fund"],
        accountingCategory: { id: "3vjrkx5l-mnv904qj-jmq8bwa7-zdygoe3d" }
      }
    }

    response_body = oc_api_request(query: query, variables: variables, event_type: 'payout_proxy_collective')
    return nil unless response_body

    data = response_body.dig('data', 'createExpense')
    return unless data.is_a?(Hash) && data['id'].present? && data['legacyId'].present? && data['status'].present?
    puts "Draft expense created successfully and invitation sent:"
    puts JSON.pretty_generate(data)
    inv = record_expense_invitation(data)
    log_event('expense_created', invitation_record: inv, metadata: { legacy_id: data['legacyId'], vendor_slug: vendor.slug })
    inv
  end

  def check_collective_existence(slug)
    query = <<-GQL
      query($slug: String!) {
        account(slug: $slug) {
          id
          slug
        }
      }
    GQL
  
    variables = { slug: slug }
    payload = { query: query, variables: variables }.to_json
  
    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )
  
    response_body = JSON.parse(response.body)
    
    if response_body['data'] && response_body['data']['account']
      puts "Collective exists with slug: #{slug}"
      return response_body['data']['account']
    elsif response_body['errors']
      puts "Error checking collective existence: #{response_body['errors']}"
      return nil
    else
      puts "No existing collective with slug: #{slug}"
      return nil
    end
  end

  def find_or_create_proxy_collective(url)
    ProxyCollective.find_or_create_by_website(url)
  end

  def add_funds_to_proxy_collective(proxy_collective_slug, amount_cents, description)
    return if funding_rejected?
    query = <<-GQL
      mutation AddFunds($fromAccount: AccountReferenceInput!, $account: AccountReferenceInput!, $amount: AmountInput!, $description: String!) {
        addFunds(
          fromAccount: $fromAccount,
          account: $account,
          amount: $amount,
          description: $description
        ) {
          id
          amount {
            value
            currency
          }
          description
        }
      }
    GQL

    variables = {
        "fromAccount": { "slug": fund.oc_project_slug },
        "account": { "slug": proxy_collective_slug },
        "amount": { "valueInCents": amount_cents, "currency": "USD" },
        "description": "Funding for proxy collective services"
    }

    payload = { query: query, variables: variables }.to_json

    response = Faraday.post(
      "https://#{ENV['OPENCOLLECTIVE_DOMAIN']}/api/graphql/v2?personalToken=#{ENV['OPENCOLLECTIVE_TOKEN']}",
      payload,
      { 'Content-Type' => 'application/json' }
    )
  
    response_body = JSON.parse(response.body)

    if response_body['errors']
      puts "Error adding funds to proxy collective: #{response_body['errors']}"
    else
      puts "Funds added to proxy collective successfully:"
      puts JSON.pretty_generate(response_body['data']['addFunds'])
      response_body['data']['addFunds']
    end
  end

  def funder_names
    allocation.funder_names
  end

  def decline_deadline
    created_at + 14.days
  end

  def allocation_payout_date
    created_at + 28.days
  end

  def create_invite
    return if funding_source.present?
    return unless contact_email.present?

    with_lock do
      create_invitation!(email: contact_email) unless reload_invitation
    end
  end

  def record_expense_invitation(data, email: contact_email)
    with_lock do
      inv = reload_invitation
      inv = nil if inv&.member_invitation_id.present? && inv.member_invitation_id != data['legacyId'].to_s
      inv = nil if inv && email.present? && !inv.email.to_s.casecmp?(email)
      inv ||= Invitation.new(project_allocation: self, email: email)
      inv.update!(status: data['status'], member_invitation_id: data['legacyId'], data: data)
      association(:invitation).reset
      inv
    end
  end

  def send_invitation
    return if funding_source.present?
    return if invitation.present?
    return if funding_rejected?

    unless contact_email.present?
      log_event('invitation_contact_unresolved', status: 'pending', metadata: {
        recipient_url: project.contact_recipient_url,
        candidates: project.contact_candidates
      })
      return
    end

    inv = create_invite
    return unless inv

    log_event('invitation_created', invitation_record: inv, metadata: { email: inv.email })
    inv.send_email
    inv
  end

  def send_expense_invite_email
    return unless invitation.present?
    invitation.send_expense_invite_email
  end

  def reject_funding!
    project.update!(funding_rejected: true)
    log_event('funding_rejected', message: "Funding rejected for project: #{project.to_s}")
    project.project_allocations.each do |pa|
      next unless pa.invitation.present?
      pa.invitation.update!(rejected_at: Time.now)
      pa.log_event('invitation_rejected', invitation_record: pa.invitation)
    end
  end

  def accept_funding!
    project.update!(funding_rejected: false)
    log_event('funding_accepted', message: "Funding accepted for project: #{project.to_s}")
    project.project_allocations.each do |pa|
      next unless pa.invitation.present?
      pa.invitation.update!(accepted_at: Time.now)
      pa.log_event('invitation_accepted', invitation_record: pa.invitation)
    end
  end

  def funding_rejected?
    project.funding_rejected?
  end

  def invitation_accepted?
    invitation.present? && invitation.accepted_at.present?
  end

  def find_transaction
    return unless amount_cents&.positive?

    order_ids = events.successes.for_type('payout_osc_collective')
      .select(Arel.sql("metadata #>> '{response,createOrder,order,id}'"))
    reconciled_ids = events.successes.for_type('payout_attempt').where("metadata->>'kind' = 'osc'")
      .select(Arel.sql("metadata->>'receipt_id'"))
    debits = fund.transactions.expenses.where(transaction_kind: 'BALANCE_TRANSFER', currency: 'USD', amount: -amount_cents / 100.0)
    debits.where("transactions.order->>'id' IN (?) OR transactions.order->>'id' IN (?)", order_ids, reconciled_ids).first ||
      LegacyTransfer.find(self, debits)
  end

  def payment_status
    expense = allocation_invitation
    return expense.status if expense
    return 'PAID' if find_transaction
    if paid? && !approved_funding_source? && !events.for_type('payout_osc_collective').exists?
      return 'PAID'
    end
    nil
  end

  def status
    funding_rejected? ? 'REJECTED' : payment_status
  end

  def success?
    Invitation::APPROVED_EXPENSE_STATUSES.include?(status)
  end

  def log_event(event_type, status: 'success', message: nil, metadata: {}, invitation_record: nil)
    events.create!(
      event_type: event_type,
      status: status,
      message: message,
      metadata: metadata,
      fund_id: fund_id,
      allocation_id: allocation_id,
      invitation: invitation_record
    )
  end
end
