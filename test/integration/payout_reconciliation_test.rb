require 'test_helper'
require 'rake'

class PayoutReconciliationTest < ActionDispatch::IntegrationTest
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:reconcile_payouts')
    @task = Rake::Task['funds:reconcile_payouts']
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund)
    @project = create(:project, funding_rejected: false, owner: { 'login' => 'example', 'email' => 'maintainer@example.com' })
  end

  def oc_request(operation)
    stub_request(:post, /graphql\/v2/).with { |r| JSON.parse(r.body).fetch('query').include?(operation) }
  end

  def allocation_for(source, amount_cents: 5000)
    create(:project_allocation, allocation: @allocation, fund: @fund, project: @project, funding_source: source, amount_cents: amount_cents)
  end

  def expenses(*nodes, total: nodes.size)
    { body: { data: { expenses: { totalCount: total, nodes: nodes } } }.to_json }
  end

  def expense(reference, **overrides)
    { id: 'expense-id', legacyId: 285877, status: 'DRAFT', amount: 5000, currency: 'USD', reference: reference,
      draftKey: 'key', draft: { payee: { email: 'maintainer@example.com' } },
      account: { slug: @fund.oc_project_slug }, payee: { slug: 'fund-admin' } }.merge(overrides)
  end

  def orders(*nodes, total: nodes.size)
    { body: { data: { account: { orders: { totalCount: total, nodes: nodes } } } }.to_json }
  end

  def osc_attempt
    source = create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/example', collective: { 'host' => 'opensource' })
    pa = allocation_for(source)
    oc_request('createOrder').to_timeout
    pa.payout
    WebMock.reset!
    Fund.any_instance.stubs(:sync_transactions)
    pa
  end

  def reconcile
    travel(2.hours) { @task.execute }
  end

  def attempt
    ProjectAllocationEvent.where(event_type: ProjectAllocationEvent::ATTEMPT_EVENTS).sole.reload
  end

  def unknown_invite
    pa = allocation_for(nil)
    oc_request('draftExpenseAndInviteUser').to_timeout
    pa.payout
    WebMock.reset!
    pa
  end

  test 'an invite created despite a timeout is recorded and not drafted again' do
    pa = unknown_invite
    oc_request('expenses(').to_return(expenses(expense(attempt.payout_reference)))

    reconcile

    assert_requested(:post, /graphql\/v2/, times: 1) { |req| JSON.parse(req.body).dig('variables', 'searchTerm') == attempt.payout_reference }
    assert attempt.success?
    assert pa.reload.paid_at
    assert_equal '285877', pa.invitation.member_invitation_id
    assert_equal 'key', pa.invitation.draft_key
    assert_equal pa.invitation, attempt.invitation
    event = pa.events.for_type('payout_reconciled').sole
    assert_equal({ 'reference' => attempt.payout_reference, 'attempt_id' => attempt.id, 'outcome' => 'found', 'expense_id' => 285877 }, event.metadata)

    drafts = oc_request('draftExpenseAndInviteUser')
    pa.payout
    assert_not_requested drafts
  end

  test 'an invite missing on Open Collective is released and retried once' do
    pa = unknown_invite
    oc_request('expenses(').to_return(expenses(expense("#{attempt.payout_reference}0")))

    reconcile

    first = attempt
    assert_equal 'error', first.status
    assert_equal 'not_found', pa.events.for_type('payout_reconciled').sole.metadata['outcome']

    drafts = oc_request('draftExpenseAndInviteUser').to_return(body: {
      data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285878, status: 'DRAFT', draftKey: 'key' } }
    }.to_json)
    2.times { pa.payout }
    assert_requested drafts, times: 1
    assert pa.reload.paid_at
    assert ProjectAllocationEvent.for_type('payout_attempt').where.not(id: first.id).sole.success?
  end

  [
    ['an expense for a different amount', ->(ref) { [expense(ref, amount: 4000)] }],
    ['two expenses with the same reference', ->(ref) { [expense(ref), expense(ref, legacyId: 285878)] }],
    ['an invite draft without a draft key', ->(ref) { [expense(ref, draftKey: nil)] }],
    ['an invite draft for another recipient', ->(ref) { [expense(ref, draft: { payee: { email: 'other@example.com' } })] }],
    ['an invite draft whose recipient is unreadable', ->(ref) { [expense(ref, draft: { payee: { slug: 'x' } })] }]
  ].each do |name, nodes|
    test "#{name} keeps the attempt pending and fails the task" do
      pa = unknown_invite
      oc_request('expenses(').to_return(expenses(*instance_exec(attempt.payout_reference, &nodes)))

      error = assert_raises(PayoutReconciliation::Error) { reconcile }

      assert_includes error.message, attempt.payout_reference
      assert attempt.pending?
      assert_nil pa.reload.paid_at
      assert pa.events.errors.for_type('payout_reconciled').exists?
    end
  end

  test 'a failed or truncated lookup keeps the attempt pending' do
    pa = unknown_invite
    oc_request('expenses(').to_return({ status: 502, body: 'Bad gateway' }, expenses(total: 11))

    2.times { assert_raises(PayoutReconciliation::Error) { reconcile } }

    assert attempt.pending?
    assert_equal %w[lookup_failed lookup_failed], pa.events.for_type('payout_reconciled').pluck(Arel.sql("metadata->>'outcome'"))
  end

  test 'a recent attempt is left for its request to finish' do
    unknown_invite
    lookup = oc_request('expenses(')

    @task.execute

    assert_not_requested lookup
    assert attempt.pending?
  end

  test 'a vendor expense found by reference is approved by the next payout' do
    source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example')
    vendor = create(:proxy_collective, name: source.url, website: source.url, payout_method: { type: 'OTHER' })
    pa = allocation_for(source)
    oc_request('createExpense').to_timeout
    @allocation.payout
    WebMock.reset!
    receipt = expense(attempt.payout_reference, status: 'PENDING', draft: nil, payee: { slug: vendor.slug })
    oc_request('expenses(').to_return(expenses(receipt))

    reconcile

    assert attempt.success?
    assert_nil pa.reload.paid_at
    assert_equal [pa.id], pa.invitation.data['aggregated_allocation_ids']

    oc_request('expense(id:').to_return(body: { data: { expense: receipt } }.to_json)
    approve = oc_request('processExpense').to_return(body: { data: { processExpense: { id: 'expense-id', status: 'APPROVED' } } }.to_json)
    @allocation.payout
    assert_requested approve, times: 1
    assert pa.reload.paid_at
  end

  test 'a balance transfer found in the ledger marks the allocation paid and funded' do
    source = create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/example', collective: { 'host' => 'opensource' })
    pa = allocation_for(source)
    oc_request('createOrder').to_timeout
    pa.payout
    WebMock.reset!
    transfer = create(:transaction, fund: @fund, transaction_type: 'DEBIT', transaction_kind: 'BALANCE_TRANSFER', amount: -50.0,
      account: 'example', order: { 'id' => 'order-id', 'customData' => { 'reference' => attempt.payout_reference } })
    Fund.any_instance.expects(:sync_transactions).once

    reconcile

    assert attempt.success?
    assert_equal 'order-id', attempt.metadata['receipt_id']
    assert_equal transfer.created_at, pa.reload.paid_at
    assert pa.funded?
    assert_equal 'PAID', pa.payment_status
  end

  test 'a balance transfer is only released after a ledger import and a readable order list' do
    pa = osc_attempt
    Fund.any_instance.stubs(:sync_transactions).raises(Fund::TransactionImport::Error, 'HTTP 502')

    assert_raises(PayoutReconciliation::Error) { reconcile }
    assert attempt.pending?

    Fund.any_instance.stubs(:sync_transactions)
    oc_request('orders(').to_return(orders({ id: 'other', legacyId: 1, status: 'PAID', customData: {} }))
    reconcile

    assert_requested(:post, /graphql\/v2/, times: 1) { |req| JSON.parse(req.body).dig('variables', 'slug') == @fund.oc_project_slug }
    assert_equal 'error', attempt.status
    assert_equal %w[lookup_failed not_found], pa.events.for_type('payout_reconciled').order(:id).pluck(Arel.sql("metadata->>'outcome'"))
  end

  [
    ['unreadable custom data', ->(_) { orders({ id: 'other', legacyId: 1, status: 'PAID', customData: nil }) }, 'lookup_failed'],
    ['more orders than one page', ->(_) { orders(total: 101) }, 'lookup_failed'],
    ['an order in ERROR with the reference', ->(ref) { orders({ id: 'order-id', legacyId: 9, status: 'ERROR', customData: { reference: ref } }) }, 'order_without_transaction']
  ].each do |name, response, outcome|
    test "a transfer with #{name} stays pending for review" do
      pa = osc_attempt
      oc_request('orders(').to_return(instance_exec(attempt.payout_reference, &response))

      assert_raises(PayoutReconciliation::Error) { reconcile }

      assert attempt.pending?
      assert_nil pa.reload.paid_at
      assert_equal outcome, pa.events.for_type('payout_reconciled').sole.metadata['outcome']
    end
  end

  test 'a recovered invite is recorded for the reserved recipient after the contact changes' do
    pa = unknown_invite
    @project.update!(owner: { 'login' => 'example', 'email' => 'new-contact@example.com' })
    oc_request('expenses(').to_return(expenses(expense(attempt.payout_reference)))

    reconcile

    assert attempt.success?
    assert_equal 'maintainer@example.com', pa.reload.invitation.email
    assert_nil pa.invitation.data['draft']
  end

  test 'a collective draft is matched on the invited collective' do
    source = create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/other', collective: { 'host' => 'other-host' })
    pa = allocation_for(source)
    oc_request('draftExpenseAndInviteUser').to_timeout
    pa.payout
    WebMock.reset!
    oc_request('expenses(').to_return(expenses(expense(attempt.payout_reference, draftKey: nil, draft: { payee: { slug: 'other' } })))

    reconcile

    assert attempt.success?
    assert pa.reload.paid_at
  end

  test 'a legacy hyphenated reference is left for manual reconciliation' do
    source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example')
    pa = allocation_for(source)
    legacy = travel(-2.hours) { pa.log_event('proxy_expense_attempt', status: 'pending', metadata: { allocation_ids: [pa.id], amount_cents: 5000 }) }
    lookup = stub_request(:post, /graphql\/v2/)

    error = assert_raises(PayoutReconciliation::Error) { @task.execute }

    assert_includes error.message, "funds-proxy-#{legacy.id}: unsearchable"
    assert_not_requested lookup
    assert legacy.reload.pending?
  end
end
