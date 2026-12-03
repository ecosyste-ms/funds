class PayoutReconciliation
  class Error < StandardError; end

  # Attempts younger than this may still have a request in flight.
  SETTLE_TIME = 1.hour

  EXPENSES_QUERY = <<~GRAPHQL
    query($account: AccountReferenceInput!, $searchTerm: String!) {
      expenses(account: $account, searchTerm: $searchTerm, limit: 10) {
        totalCount
        nodes {
          id
          legacyId
          status
          amount
          currency
          reference
          draftKey
          draft
          account { slug }
          payee { slug }
        }
      }
    }
  GRAPHQL

  ORDERS_QUERY = <<~GRAPHQL
    query($slug: String!, $dateFrom: DateTime!) {
      account(slug: $slug) {
        orders(filter: OUTGOING, dateFrom: $dateFrom, limit: 100) {
          totalCount
          nodes {
            id
            legacyId
            status
            customData
            amount { valueInCents currency }
            toAccount { slug }
          }
        }
      }
    }
  GRAPHQL

  def self.run
    unresolved = []
    GithubSponsorsExport.with_payout_lock do
      attempts = ProjectAllocationEvent.where(event_type: ProjectAllocationEvent::ATTEMPT_EVENTS, status: 'pending')
        .where(created_at: ...SETTLE_TIME.ago).preload(:fund, project_allocation: :project).order(:id).to_a
      attempts.group_by(&:fund).each do |fund, fund_attempts|
        ledger_synced = sync_ledger(fund) if fund_attempts.any? { |attempt| attempt.metadata['kind'] == 'osc' }
        fund_attempts.each do |attempt|
          outcome = new(attempt, ledger_synced: ledger_synced).reconcile
          unresolved << "#{attempt.payout_reference}: #{outcome}" unless %w[found not_found].include?(outcome)
        end
      end
    end
    raise Error, "Payout attempts need review:\n#{unresolved.join("\n")}" if unresolved.any?
  end

  def self.sync_ledger(fund)
    fund.sync_transactions
    true
  rescue Fund::TransactionImport::Error => error
    Rails.logger.error("Ledger import failed for #{fund.slug} during payout reconciliation: #{error.message}")
    false
  end

  attr_reader :attempt, :pa

  def initialize(attempt, ledger_synced: false)
    @attempt = attempt
    @pa = attempt.project_allocation
    @ledger_synced = ledger_synced
  end

  def reference
    attempt.payout_reference
  end

  def kind
    attempt.metadata['kind'] || 'proxy'
  end

  def amount_cents
    attempt.metadata['amount_cents']
  end

  def reconcile
    kind == 'osc' ? reconcile_transfer : reconcile_expense
  end

  def reconcile_transfer
    return log('lookup_failed', 'Ledger import failed; transfer not checked') unless @ledger_synced

    matches = pa.fund.transactions.where("transactions.order->'customData'->>'reference' = ?", reference).to_a
    return find_transfer_order if matches.empty?
    return log('ambiguous', "#{matches.size} transactions carry this reference", transaction_ids: matches.map(&:uuid)) unless matches.one?

    transaction = matches.first
    unless transaction.transaction_kind == 'BALANCE_TRANSFER' && transaction.transaction_type == 'DEBIT' && transaction.currency == 'USD' &&
           (transaction.amount * 100).round == -amount_cents && transaction.account == attempt.metadata['target']
      return log('mismatch', "Transaction #{transaction.uuid} differs from the attempt", transaction_id: transaction.uuid)
    end

    order_id = transaction.order['id']
    pa.with_lock do
      attempt.update!(status: 'success', metadata: attempt.metadata.merge('receipt_id' => order_id))
      pa.update!(paid_at: transaction.created_at) unless pa.paid?
      pa.log_event('payout_completed', message: "Reconciled #{reference} with order #{order_id}")
      log('found', nil, transaction_id: transaction.uuid, order_id: order_id)
    end
  end

  # A missing debit is only proof of absence when every outgoing order since the attempt can be
  # read and none carries the reference; an order can exist without a debit, for example in ERROR.
  def find_transfer_order
    response = pa.oc_api_request(query: ORDERS_QUERY, event_type: 'payout_reconcile_lookup',
      variables: { slug: pa.fund.oc_project_slug, dateFrom: (attempt.created_at - 1.minute).iso8601 })
    page = response&.dig('data', 'account', 'orders')
    return log('lookup_failed', 'Open Collective order lookup failed') unless page.is_a?(Hash) && page['nodes'].is_a?(Array)
    return log('lookup_failed', "Order lookup returned #{page['totalCount']} orders; not all were checked") if page['totalCount'].to_i > page['nodes'].size
    if page['nodes'].any? { |node| !node['customData'].is_a?(Hash) }
      return log('lookup_failed', 'Order custom data is not readable with this token')
    end

    orders = page['nodes'].select { |node| node.dig('customData', 'reference') == reference }
    return absent if orders.empty?

    log('order_without_transaction', "Order #{orders.map { |o| "#{o['legacyId']} (#{o['status']})" }.join(', ')} has no imported transaction",
      order_ids: orders.pluck('id'))
  end

  def reconcile_expense
    if attempt.legacy_payout_reference?
      return log('unsearchable', 'Reference predates searchable references; reconcile by hand')
    end

    response = pa.oc_api_request(query: EXPENSES_QUERY, event_type: 'payout_reconcile_lookup',
      variables: { account: { slug: pa.fund.oc_project_slug }, searchTerm: reference })
    page = response&.dig('data', 'expenses')
    return log('lookup_failed', 'Open Collective expense lookup failed') unless page.is_a?(Hash) && page['nodes'].is_a?(Array)
    return log('lookup_failed', "Search returned #{page['totalCount']} expenses; not all were checked") if page['totalCount'].to_i > page['nodes'].size

    matches = page['nodes'].select { |node| node['reference'] == reference }
    return absent if matches.empty?
    return log('ambiguous', "#{matches.size} expenses carry this reference", expense_ids: matches.pluck('legacyId')) unless matches.one?

    expense = matches.first
    unless expense_matches?(expense)
      return log('mismatch', "Expense #{expense['legacyId']} differs from the attempt", expense_id: expense['legacyId'])
    end

    record_expense(expense)
  end

  def expense_matches?(expense)
    return false unless expense['amount'] == amount_cents && expense['currency'] == 'USD' &&
      expense.dig('account', 'slug') == pa.fund.oc_project_slug && expense['legacyId'].present? && expense['id'].present?

    draft = expense['status'] == 'DRAFT' ? expense['draft'] : nil
    case kind
    when 'proxy' then expense.dig('payee', 'slug') == attempt.metadata['vendor_slug']
    when 'collective' then (draft ? draft.dig('payee', 'slug') : expense.dig('payee', 'slug')) == attempt.metadata['target']
    when 'invite'
      expense['draftKey'].present? && (draft.nil? || draft.dig('payee', 'email').to_s.casecmp?(attempt.metadata['target'].to_s))
    else false
    end
  end

  def record_expense(expense)
    ids = attempt.metadata['allocation_ids']
    data = kind == 'proxy' ? expense.merge('aggregated_allocation_ids' => ids) : expense.except('draft')
    email = kind == 'invite' ? attempt.metadata['target'] : pa.contact_email
    ProjectAllocation.transaction do
      invitation = pa.record_expense_invitation(data, email: email)
      attempt.update!(status: 'success', invitation: invitation, metadata: attempt.metadata.merge('receipt_id' => invitation.member_invitation_id))
      # Proxy expenses still need approval, which the next payout run does for an existing receipt.
      unless kind == 'proxy'
        pa.update!(paid_at: Time.current) unless pa.paid?
        pa.log_event('payout_completed', invitation_record: invitation, message: "Reconciled #{reference} with expense #{invitation.member_invitation_id}")
      end
      log('found', nil, expense_id: expense['legacyId'])
    end
  end

  def absent
    ProjectAllocation.transaction do
      attempt.update!(status: 'error', message: 'Not created on Open Collective')
      log('not_found', nil)
    end
  end

  def log(outcome, message, **evidence)
    status = case outcome
             when 'found', 'not_found' then 'success'
             else 'error'
             end
    pa.log_event('payout_reconciled', status: status, message: [reference, message].compact.join(': '),
      metadata: { reference: reference, attempt_id: attempt.id, outcome: outcome, **evidence })
    outcome
  end
end
