require 'test_helper'

class AllocationPaymentEvidenceTest < ActionDispatch::IntegrationTest
  setup do
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund)
    @source = create(:funding_source, url: 'https://opencollective.com/example', platform: 'opencollective.com',
      collective: { 'host' => 'opensource' })
  end

  def member(time = nil)
    project = create(:project, funding_rejected: false)
    create(:project_allocation, allocation: @allocation, fund: @fund, project: project, funding_source: @source,
      amount_cents: 5000, paid_at: time)
  end

  def debit(time, order, **attributes)
    create(:transaction, fund: @fund, account: 'Example', transaction_kind: 'BALANCE_TRANSFER', transaction_type: 'DEBIT',
      amount: -50, currency: 'USD', created_at: time, order: { 'id' => order }, **attributes)
  end

  def check_public_totals(count)
    get api_v1_fund_allocations_path(fund_slug: @fund.slug, month_year: @allocation.slug)
    assert_response :success
    assert_equal 50.0 * count, response.parsed_body.dig('allocation_details', 'total_funded_amount', 'value')
    assert_equal count, response.parsed_body.fetch('funding_allocations').size

    get api_v1_fund_projects_path(fund_slug: @fund.slug)
    assert_response :success
    assert_equal count, response.parsed_body.fetch('funded_projects_count')
  end

  test 'a shared expense takes priority over an older direct draft throughout processing' do
    owner = member
    second = member
    create(:invitation, project_allocation: second, member_invitation_id: '10', status: 'DRAFT')
    shared = create(:invitation, project_allocation: owner, member_invitation_id: '20', status: 'APPROVED',
      data: { aggregated_allocation_ids: [owner.id, second.id] })
    @allocation.complete!
    %w[APPROVED PROCESSING SCHEDULED_FOR_PAYMENT PAID].each do |status|
      shared.update!(status: status)
      assert_equal status, second.reload.status
      check_public_totals(2)
    end
    shared.update!(status: 'REJECTED')
    check_public_totals(0)
  end

  test 'only the correct audited debit funds a modern direct allocation' do
    pa = member(Time.current)
    metadata = { response: { createOrder: { order: { id: 'order-id' } } } }
    event = pa.log_event('payout_osc_collective', status: 'error', metadata: metadata)
    tx = debit(Time.current, 'order-id')
    @allocation.complete!
    check_public_totals(0)
    event.update!(status: 'success')
    check_public_totals(1)
    original_fund = tx.fund
    other_fund = create(:fund)
    [{ currency: 'EUR' }, { amount: -20 }, { transaction_type: 'CREDIT' }, { transaction_kind: 'EXPENSE' },
     { fund: other_fund }].each do |change|
      tx.update!(change)
      check_public_totals(0)
      tx.update!(fund: original_fund, amount: -50, currency: 'USD', transaction_kind: 'BALANCE_TRANSFER', transaction_type: 'DEBIT')
      check_public_totals(1)
    end
    tx.destroy!
    check_public_totals(0)
  end

  test 'pre-audit payments to the same recipient must alternate with distinct same-day debits' do
    day = Time.utc(2025, 11, 15, 12)
    first = member(day + 2.seconds)
    second = member(day + 4.seconds)
    debit(day - 1.day, 'yesterday')
    debit(day, 'unrelated', account: 'someone-else')
    a = debit(day + 1.second, 'one')
    b = debit(day + 3.seconds, 'two')
    @allocation.complete!
    assert_equal a, first.find_transaction
    assert_equal b, second.find_transaction
    check_public_totals(2)

    b.update!(created_at: day + 1.second)
    assert_nil first.find_transaction
    assert_nil second.find_transaction
    check_public_totals(0)
    b.update!(created_at: day + 3.seconds, order: { id: 'one' })
    check_public_totals(0)
  end

  test 'an additional historical claimant cannot reuse a confirmed debit' do
    day = Time.utc(2025, 11, 15, 12)
    first = member(day + 2.seconds)
    debit(day, 'one')
    @allocation.complete!
    check_public_totals(1)
    extra = member(day + 4.seconds)
    check_public_totals(0)
    extra.destroy!
    check_public_totals(1)
    first.log_event('payout_osc_collective', status: 'error', message: 'Transfer failed')
    check_public_totals(0)
  end

  test 'bulk-loaded debits refresh stored flags when fund statistics are updated' do
    pa = member(Time.current)
    pa.log_event('payout_osc_collective', metadata: { response: { createOrder: { order: { id: 'bulk' } } } })
    attrs = build(:transaction, fund: @fund, transaction_type: 'DEBIT', transaction_kind: 'BALANCE_TRANSFER',
      amount: -50, currency: 'USD', order: { id: 'bulk' }).attributes.except('id', 'created_at', 'updated_at')
    @allocation.complete!
    Transaction.insert_all!([attrs])
    @fund.update_stats
    check_public_totals(1)
  end
end
