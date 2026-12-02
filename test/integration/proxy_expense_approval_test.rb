require 'test_helper'

class ProxyExpenseApprovalTest < ActionDispatch::IntegrationTest
  setup do
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund)
    source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example')
    @vendor = create(:proxy_collective, name: source.url, website: source.url, payout_method: { type: 'OTHER' })
    @members = [5000, 7200].map do |amount|
      create(:project_allocation, allocation: @allocation, fund: @fund, funding_source: source, amount_cents: amount)
    end
    @receipt = { id: 'expense-id', legacyId: 123, status: 'PENDING', amount: 12200, currency: 'USD',
      payee: { slug: @vendor.slug }, account: { slug: @fund.oc_project_slug } }
  end

  def oc_request(operation)
    stub_request(:post, /graphql\/v2/).with { |r| JSON.parse(r.body).fetch('query').include?(operation) }
  end

  test 'a rejected payout method leaves every project unpaid and records the provider message' do
    @vendor.update!(payout_method: nil)
    setup_request = oc_request('createPayoutMethod').to_return(body: { errors: [{ message: 'Method denied' }] }.to_json)
    create_request = oc_request('createExpense')

    @allocation.payout

    assert_requested setup_request
    assert_not_requested create_request
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert member.events.errors.exists?(message: 'Method denied')
      refute member.events.exists?(event_type: 'payout_completed')
    end
  end

  test 'an approval retry checks the existing shared expense and never creates a second one' do
    create_request = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
    approve_request = oc_request('processExpense').with { |r| JSON.parse(r.body).dig('variables', 'expense', 'id') == 'expense-id' }
      .to_return({ body: { errors: [{ message: 'Approval denied' }] }.to_json },
        { body: { data: { processExpense: { id: 'expense-id', status: 'APPROVED' } } }.to_json })
    sync_request = oc_request('expense(id:').with { |r| JSON.parse(r.body).dig('variables', 'id') == '123' }
      .to_return(body: { data: { expense: @receipt } }.to_json)

    @allocation.payout

    expense = Invitation.find_by!(member_invitation_id: '123')
    assert expense.events.errors.exists?(event_type: 'expense_approved', message: 'Approval denied')
    assert_equal 'PENDING', expense.status
    @members.each do |member|
      assert_nil member.reload.paid_at
      refute member.events.exists?(event_type: 'payout_completed')
    end

    @allocation.payout

    assert_requested create_request, times: 1
    assert_requested sync_request, times: 1
    assert_requested approve_request, times: 2
    assert_equal 'APPROVED', expense.reload.status
    @members.each do |member|
      assert member.reload.paid_at
      assert member.events.exists?(event_type: 'payout_completed')
    end
  end

  test 'a single-project retry accepts remote payment only for the same fund, vendor and amount' do
    member = @members.first
    receipt = @receipt.merge(amount: member.amount_cents)
    create_request = oc_request('createExpense').to_return(body: { data: { createExpense: receipt } }.to_json)
    approve_request = oc_request('processExpense').to_timeout
    paid = receipt.merge(status: 'PAID')
    sync_request = oc_request('expense(id:').to_return(
      { body: { data: { expense: paid.merge(amount: 100) } }.to_json },
      { body: { data: { expense: paid } }.to_json })

    member.payout
    assert_nil member.reload.paid_at
    member.payout
    assert_nil member.reload.paid_at
    refute member.funded?
    assert member.events.errors.exists?(message: 'Could not verify vendor expense 123')

    member.payout
    assert member.reload.paid_at
    assert_requested create_request, times: 1
    assert_requested approve_request, times: 1
    assert_requested sync_request, times: 2
  end

  test 'a single project cannot approve an expense belonging to a larger group' do
    create_request = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
    approve_request = oc_request('processExpense').to_return(body: { data: { processExpense: { status: 'PENDING' } } }.to_json)
    @allocation.payout
    @members.last.payout

    assert_nil @members.last.reload.paid_at
    assert @members.last.events.errors.where("message LIKE '%overlapping%123%'").exists?
    assert_requested create_request, times: 1
    assert_requested approve_request, times: 1
  end
end
