require 'test_helper'
require 'rake'

class OpenExpenseSyncTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:sync_open_expenses')
    # Drafts below have no expense_created event, so their deadline is the close after this
    # allocation's decline deadline (2026-10-28 12:00), which is always in the past.
    @pa = create(:project_allocation, created_at: Time.zone.local(2026, 10, 1, 12))
  end

  def expense(legacy_id, status)
    create(:invitation, project_allocation: @pa, member_invitation_id: legacy_id.to_s, status: status,
      data: { 'id' => "expense-#{legacy_id}", 'status' => status })
  end

  def stub_expense(legacy_id, response)
    stub_request(:post, /graphql\/v2/).with { |req| JSON.parse(req.body).dig('variables', 'id') == legacy_id.to_s }
      .to_return(response)
  end

  def receipt(legacy_id, status)
    { body: { data: { expense: { id: "expense-#{legacy_id}", legacyId: legacy_id, status: status } } }.to_json }
  end

  test 'the scheduled sync refreshes open expenses, skips final ones and reports failures' do
    approved = expense(1, 'APPROVED')
    draft = expense(2, 'DRAFT')
    failing = expense(3, 'PENDING')
    paid = expense(4, 'PAID')
    stub_expense(1, receipt(1, 'PAID'))
    stub_expense(2, receipt(2, 'PENDING'))
    stub_expense(3, status: 502, body: 'Bad gateway')
    final = stub_expense(4, receipt(4, 'PAID'))

    error = assert_raises(Invitation::SyncError) { Rake::Task['funds:sync_open_expenses'].execute }

    assert_equal 'Could not sync Open Collective expenses 3', error.message
    assert_equal 'PAID', approved.reload.status
    assert_equal 'PENDING', draft.reload.status
    assert_equal 'PENDING', failing.reload.status
    assert failing.events.errors.for_type('expense_sync_failed').exists?
    assert_not_requested final
    assert_equal 'PAID', paid.reload.status
  end

  test 'an expense deleted on Open Collective is marked deleted locally' do
    invitation = expense(1, 'DRAFT')
    stub_expense(1, body: { data: { expense: nil } }.to_json)

    assert invitation.sync.success?

    assert_equal 'DELETED', invitation.reload.status
    assert invitation.deleted_at
    event = invitation.events.for_type('expense_deleted').sole
    assert_equal 'open_collective', event.metadata['source']
    assert_equal 'DRAFT', event.metadata['old_status']
  end

  test 'month-end deletion refreshes each draft and only deletes the ones still in draft' do
    submitted = expense(1, 'DRAFT')
    unsynced = expense(2, 'DRAFT')
    abandoned = expense(3, 'DRAFT')
    stub_expense(1, receipt(1, 'PENDING'))
    stub_expense(2, status: 502, body: 'Bad gateway')
    stub_expense(3, receipt(3, 'DRAFT'))
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('deleteExpense') }
      .to_return(body: { data: { deleteExpense: { id: 'expense-3' } } }.to_json)

    assert_equal [@pa.allocation_id], Invitation.delete_expired

    assert_requested(:post, /graphql\/v2/, times: 1) { |req| req.body.include?('deleteExpense') }
    assert_requested(:post, /graphql\/v2/, times: 1) { |req| JSON.parse(req.body).dig('variables', 'expense', 'id') == 'expense-3' }
    assert_equal 'PENDING', submitted.reload.status
    assert_nil unsynced.reload.deleted_at
    assert abandoned.reload.deleted_at
  end

  test 'the webhook worker raises so a failed sync is retried' do
    invitation = expense(1, 'PENDING')
    stub_expense(1, status: 502, body: 'Bad gateway')

    assert_raises(Invitation::SyncError) { SyncInviteWorker.new.perform(invitation.id) }

    stub_expense(1, receipt(1, 'APPROVED'))
    SyncInviteWorker.new.perform(invitation.id)
    assert_equal 'APPROVED', invitation.reload.status
  end

  test 'month-end close holds an allocation whose expired draft could not be confirmed' do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:complete_allocations')
    unsynced = expense(1, 'DRAFT')
    stub_expense(1, status: 502, body: 'Bad gateway')
    other = create(:allocation, fund: create(:fund))

    error = assert_raises(GithubSponsorsExport::ReconciliationError) { capture_io { Rake::Task['funds:complete_allocations'].execute } }

    assert_includes error.message, "expired drafts that could not be confirmed and deleted in allocations #{@pa.allocation_id}"
    assert_nil @pa.allocation.reload.completed_at
    assert_nil unsynced.reload.deleted_at
    assert other.reload.completed_at
  end

  test 'the daily sync records an expense that raises and carries on' do
    broken = expense(1, 'PENDING')
    later = expense(2, 'PENDING')
    stub_expense(1, body: 'null')
    stub_expense(2, receipt(2, 'APPROVED'))

    error = assert_raises(Invitation::SyncError) { Rake::Task['funds:sync_open_expenses'].execute }

    assert_equal 'Could not sync Open Collective expenses 1', error.message
    assert_equal 'Response body is not a JSON object', broken.events.errors.for_type('expense_sync_failed').sole.message
    assert_equal 'APPROVED', later.reload.status
  end

  test 'an exception while syncing one expense is recorded and the rest still sync' do
    broken = expense(1, 'PENDING')
    later = expense(2, 'PENDING')
    stub_expense(2, receipt(2, 'APPROVED'))
    original = Invitation.instance_method(:sync)
    Invitation.define_method(:sync) { |&block| member_invitation_id == '1' ? raise(NoMethodError, 'boom') : original.bind(self).call(&block) }

    assert_raises(Invitation::SyncError) { Rake::Task['funds:sync_open_expenses'].execute }

    assert_equal 'NoMethodError: boom', broken.events.errors.for_type('expense_sync_failed').sole.message
    assert_equal 'APPROVED', later.reload.status
  ensure
    Invitation.define_method(:sync, original) if original
  end
end
