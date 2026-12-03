require 'test_helper'
require 'rake'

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
    vendor_data = { id: 'oc-vendor', legacyId: 987, slug: @vendor.slug, name: @vendor.name }
    @vendor.destroy!
    vendor_request = oc_request('createVendor').to_return(body: { data: { createVendor: vendor_data } }.to_json)
    setup_request = oc_request('createPayoutMethod').to_return(status: 403, body: { errors: [{ message: 'Method denied' }] }.to_json)
    create_request = oc_request('createExpense')

    @allocation.payout

    @allocation.payout
    assert_requested vendor_request, times: 1
    assert_requested setup_request, times: 2
    assert_not_requested create_request
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert_equal ['HTTP 403: Method denied'] * 2, member.events.for_type('payout_failed').order(:id).pluck(:message)
      refute member.events.exists?(event_type: 'payout_completed')
    end
  end

  [
    ['GraphQL errors', { body: { errors: [{ message: 'Vendor denied' }] }.to_json }, 'Could not create vendor: Vendor denied'],
    ['an HTTP error', { status: 502, body: 'Bad gateway' }, 'Could not create vendor: HTTP 502'],
    ['no vendor', { body: { data: { createVendor: nil } }.to_json }, 'Open Collective did not return the created vendor']
  ].each do |name, response, message|
    test "vendor creation with #{name} records the reason and creates no local vendor" do
      @vendor.destroy!
      oc_request('createVendor').to_return(response)
      create_request = oc_request('createExpense')

      assert_no_difference('ProxyCollective.count') { @allocation.payout }

      assert_not_requested create_request
      @members.each do |member|
        assert_nil member.reload.paid_at
        assert_equal message, member.events.errors.for_type('payout_failed').sole.message
      end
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

    @vendor.update!(payout_method: nil)
    setup_request = oc_request('createPayoutMethod').to_return(
      { status: 403, body: { errors: [{ message: 'Method denied' }] }.to_json },
      { body: { data: { createPayoutMethod: { id: 'method-id' } } }.to_json })
    @allocation.payout

    assert_requested approve_request, times: 1
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert member.events.errors.exists?(event_type: 'payout_failed', message: 'HTTP 403: Method denied', invitation: expense)
    end
    @allocation.payout

    assert_requested setup_request, times: 2
    assert_requested create_request, times: 1
    assert_requested sync_request, times: 2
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
    @vendor.update!(payout_method: nil)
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

  test 'an unknown create outcome blocks retries by any member until reconciled' do
    reference = nil
    create_request = oc_request('createExpense').to_return do |req|
      reference = JSON.parse(req.body).dig('variables', 'expense', 'reference')
      raise Faraday::TimeoutError
    end
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:payout')
    2.times { assert_raises(GithubSponsorsExport::ReconciliationError) { Rake::Task['funds:payout'].execute } }
    @members.last.payout
    @members.first.funding_source.update!(github_sponsors: { 'minimum_sponsorship_amount' => 250 })
    @allocation.payout
    @members.last.update!(funding_source: nil)
    @members.last.payout

    attempt = ProjectAllocationEvent.for_type('proxy_expense_attempt').sole
    assert_equal attempt.payout_reference, reference
    assert_match(/\Afunds_proxy_\h{16}\z/, reference)
    assert_equal 'pending', attempt.status
    assert_equal @members.map(&:id).sort, attempt.metadata.fetch('allocation_ids')
    assert_requested create_request, times: 1
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert_includes member.events.errors.for_type('payout_failed').last.message, reference
    end
  end

  [nil, 'different-expense'].each do |id|
    test "an approval receipt with ID #{id.inspect} cannot complete a different expense" do
      oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
      oc_request('processExpense').to_return(body: { data: { processExpense: { status: 'APPROVED', id: id }.compact } }.to_json)
      @allocation.payout
      @members.each do |member|
        assert_nil member.reload.paid_at
        assert_equal 1, member.events.errors.for_type('payout_failed').count
      end
    end
  end

  %w[PROCESSING SCHEDULED_FOR_PAYMENT].each do |status|
    test "retry recognizes a verified #{status} expense after approval times out" do
      create_request = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
      approve_request = oc_request('processExpense').to_timeout
      sync_request = oc_request('expense(id:').to_return(body: { data: { expense: @receipt.merge(status: status) } }.to_json)
      @allocation.payout
      @allocation.payout
      assert_requested create_request, times: 1
      assert_requested approve_request, times: 1
      assert_requested sync_request
      @members.each do |member|
        assert member.reload.paid_at
        assert_equal '123', member.events.for_type('payout_completed').sole.invitation.member_invitation_id
      end
    end
  end

  test 'an unsaved local receipt leaves the remote reference available for reconciliation' do
    creates = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
    Invitation.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(Invitation.new))
    2.times { @allocation.payout }
    attempt = ProjectAllocationEvent.for_type('proxy_expense_attempt').sole
    assert attempt.pending?
    assert_requested creates, times: 1
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert_includes member.events.for_type('payout_failed').first.message, attempt.payout_reference
    end
  end

  test 'HTTP approval failure and a mismatched sync receipt keep the group unpaid' do
    creates = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
    approvals = oc_request('processExpense').to_return(status: 403, body: { errors: [{ message: 'Approval denied' }] }.to_json)
    oc_request('expense(id:').to_return(body: { data: { expense: @receipt.merge(legacyId: 999, status: 'PAID') } }.to_json)
    2.times { @allocation.payout }
    expense = Invitation.find_by!(member_invitation_id: '123')
    assert expense.events.errors.exists?(event_type: 'expense_sync_failed', message: 'Missing or mismatched expense receipt')
    assert_equal 'PENDING', expense.status
    assert_requested creates, times: 1
    assert_requested approvals, times: 1
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert_equal 'HTTP 403: Approval denied', member.events.for_type('payout_failed').first.message
    end
  end

  test 'a locally deleted expense blocks creation and identifies the deleted expense' do
    create_request = oc_request('createExpense').to_return(body: { data: { createExpense: @receipt } }.to_json)
    oc_request('processExpense').to_timeout
    @allocation.payout
    Invitation.find_by!(member_invitation_id: '123').update!(deleted_at: Time.current)
    @allocation.payout
    assert_requested create_request, times: 1
    @members.each do |member|
      assert_nil member.reload.paid_at
      assert_equal 'Reconcile deleted Open Collective expense 123', member.events.errors.for_type('payout_failed').last.message
    end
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
