require 'test_helper'

class PayoutAttemptsTest < ActionDispatch::IntegrationTest
  setup do
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund)
    @project = create(:project, funding_rejected: false, owner: { 'login' => 'example', 'email' => 'maintainer@example.com' })
  end

  def allocation_for(source)
    create(:project_allocation, allocation: @allocation, fund: @fund, project: @project, funding_source: source, amount_cents: 5000)
  end

  def osc_allocation
    allocation_for(create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/example', collective: { 'host' => 'opensource' }))
  end

  def oc_request(operation)
    stub_request(:post, /graphql\/v2/).with { |r| JSON.parse(r.body).fetch('query').include?(operation) }
  end

  def order(status: 'PAID', value: 50.0)
    { data: { createOrder: { order: { id: 'order-id', status: status, amount: { value: value, currency: 'USD' } } } } }.to_json
  end

  def attempt
    ProjectAllocationEvent.for_type('payout_attempt').sole
  end

  test 'a balance transfer with an unknown outcome is not sent again' do
    pa = osc_allocation
    request = oc_request('createOrder').to_timeout

    2.times { pa.payout }

    assert_requested request, times: 1
    assert_nil pa.reload.paid_at
    assert attempt.pending?
    assert_match(/\Afunds_osc_\h{16}\z/, attempt.payout_reference)
    assert_equal({ 'kind' => 'osc', 'allocation_ids' => [pa.id], 'amount_cents' => 5000, 'target' => 'example',
      'reference' => attempt.payout_reference }, attempt.metadata)
    assert_includes pa.events.errors.for_type('payout_failed').last.message, attempt.payout_reference
  end

  test 'a balance transfer carries its reference and uses the fund balance' do
    pa = osc_allocation
    oc_request('createOrder').to_return(body: order)

    pa.payout

    assert_requested(:post, /graphql\/v2/, times: 1) do |req|
      variables = JSON.parse(req.body).fetch('variables')
      assert_equal({ 'reference' => attempt.payout_reference }, variables.fetch('customData'))
      assert_not variables.key?('paymentMethodId')
      true
    end
    assert pa.reload.paid_at
    assert attempt.success?
    assert_equal 'order-id', attempt.metadata['receipt_id']
  end

  [{ status: 'ERROR' }, { value: 49.0 }].each do |receipt|
    test "an order receipt with #{receipt} does not mark the allocation paid" do
      pa = osc_allocation
      request = oc_request('createOrder').to_return(body: order(**receipt))

      2.times { pa.payout }

      assert_requested request, times: 1
      assert_nil pa.reload.paid_at
      assert attempt.pending?
    end
  end

  test 'an email invite with an unknown outcome is not drafted again' do
    pa = allocation_for(nil)
    oc_request('draftExpenseAndInviteUser').to_return(status: 502, body: 'Bad gateway')

    2.times { pa.payout }

    assert_requested(:post, /graphql\/v2/, times: 1) do |req|
      assert_equal attempt.payout_reference, JSON.parse(req.body).dig('variables', 'expense', 'reference')
      assert_match(/\Afunds_invite_\h{16}\z/, attempt.payout_reference)
      true
    end
    assert_nil pa.reload.paid_at
    assert_nil pa.invitation
    assert attempt.pending?
  end

  test 'a collective invite rejected by Open Collective stays pending until reconciled' do
    pa = allocation_for(create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/other', collective: { 'host' => 'other-host' }))
    request = oc_request('draftExpenseAndInviteUser').to_return(body: { errors: [{ message: 'Account not found' }] }.to_json)

    2.times { pa.payout }

    assert_requested request, times: 1
    assert_equal 'collective', attempt.metadata['kind']
    assert_nil pa.reload.paid_at
  end

  test 'a confirmed invite links the expense to the attempt' do
    pa = allocation_for(nil)
    oc_request('draftExpenseAndInviteUser').to_return(body: {
      data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285877, status: 'DRAFT', draftKey: 'key' } }
    }.to_json)

    pa.payout

    assert pa.reload.paid_at
    assert attempt.success?
    assert_equal pa.invitation, attempt.invitation
    assert_equal '285877', attempt.metadata['receipt_id']
    assert_equal attempt.payout_reference, pa.invitation.events.for_type('expense_created').sole.metadata['reference']
  end

  test 'an unsaved invite receipt leaves the attempt pending without raising' do
    pa = allocation_for(nil)
    request = oc_request('draftExpenseAndInviteUser').to_return(body: {
      data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285877, status: 'DRAFT', draftKey: 'key' } }
    }.to_json)
    Invitation.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(Invitation.new))

    assert_nothing_raised { 2.times { pa.payout } }

    assert_requested request, times: 1
    assert attempt.pending?
    assert_includes pa.events.errors.for_type('payout_failed').first.message, attempt.payout_reference
  end

  test 'a pending invite attempt blocks a vendor payout for the same allocation' do
    source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example')
    create(:proxy_collective, name: source.url, website: source.url, payout_method: { type: 'OTHER' })
    pa = allocation_for(source)
    pending = pa.log_event('payout_attempt', status: 'pending', metadata: { kind: 'invite', allocation_ids: [pa.id] })
    request = stub_request(:post, /graphql\/v2/)

    @allocation.payout

    assert_not_requested request
    assert_nil pa.reload.paid_at
    assert_includes pa.events.errors.for_type('payout_failed').last.message, pending.payout_reference
  end

  test 'a pending transfer attempt blocks approving an earlier vendor expense' do
    source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example')
    vendor = create(:proxy_collective, name: source.url, website: source.url, payout_method: { type: 'OTHER' })
    pa = allocation_for(source)
    create(:invitation, project_allocation: pa, member_invitation_id: '123', status: 'PENDING',
      data: { 'id' => 'expense-id', 'status' => 'PENDING', 'amount' => 5000, 'currency' => 'USD',
        'payee' => { 'slug' => vendor.slug }, 'account' => { 'slug' => @fund.oc_project_slug }, 'aggregated_allocation_ids' => [pa.id] })
    pending = pa.log_event('payout_attempt', status: 'pending', metadata: { kind: 'osc', allocation_ids: [pa.id] })
    request = stub_request(:post, /graphql\/v2/)

    @allocation.payout

    assert_not_requested request
    assert_nil pa.reload.paid_at
    assert_includes pa.events.errors.for_type('payout_failed').last.message, pending.payout_reference
  end

  test 'a failed paid_at write after a confirmed transfer keeps the attempt pending' do
    pa = osc_allocation
    request = oc_request('createOrder').to_return(body: order)
    ProjectAllocation.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(ProjectAllocation.new))

    assert_nothing_raised { pa.payout }
    ProjectAllocation.any_instance.unstub(:update!)
    pa.payout

    assert_requested request, times: 1
    assert attempt.pending?
    assert_nil pa.reload.paid_at
  end

  test 'an email invite without a draft key is left for reconciliation' do
    pa = allocation_for(nil)
    request = oc_request('draftExpenseAndInviteUser').to_return(body: {
      data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285877, status: 'DRAFT', draftKey: nil } }
    }.to_json)

    2.times { pa.payout }

    assert_requested request, times: 1
    assert attempt.pending?
    assert_nil pa.reload.paid_at
  end
end
