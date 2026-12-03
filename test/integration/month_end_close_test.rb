require 'test_helper'
require 'rake'

class MonthEndCloseTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:complete_allocations')
    @task = Rake::Task['funds:complete_allocations']
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund)
  end

  def allocation_with(**attrs)
    create(:project_allocation, allocation: @allocation, fund: @fund, funding_source: nil, amount_cents: 5000,
      project: create(:project, funding_rejected: false), **attrs)
  end

  test 'a pending payout attempt holds its allocation open and fails the close' do
    held = allocation_with
    attempt = held.log_event('payout_attempt', status: 'pending', metadata: { kind: 'osc', allocation_ids: [held.id] })
    other = create(:allocation, fund: create(:fund))

    error = assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }

    assert_includes error.message, attempt.payout_reference
    assert_nil @allocation.reload.completed_at
    assert other.reload.completed_at
  end

  test 'closing records every unpaid project allocation with its last failure' do
    failed = allocation_with
    failed.log_event('payout_failed', status: 'error', message: 'first')
    last = failed.log_event('payout_failed', status: 'error', message: 'HTTP 502')
    skipped = allocation_with
    allocation_with(paid_at: Time.current)
    allocation_with(project: create(:project, funding_rejected: true))

    assert_output(/project allocation #{failed.id} unpaid \(5000 cents\)/) { @task.execute }

    assert @allocation.reload.completed_at
    closed = ProjectAllocationEvent.for_type('allocation_closed_unpaid').order(:project_allocation_id)
    assert_equal [failed.id, skipped.id], closed.pluck(:project_allocation_id)
    assert_equal 'HTTP 502', closed.first.message
    assert_equal({ 'amount_cents' => 5000, 'payment_status' => nil, 'last_failure_event_id' => last.id }, closed.first.metadata)
    assert_nil closed.last.message
    assert closed.all?(&:error?)
  end

  test 'closing classifies roll-overs by payment evidence instead of paid_at' do
    deleted = allocation_with(paid_at: Time.current)
    create(:invitation, project_allocation: deleted, member_invitation_id: '1', status: 'DELETED', deleted_at: Time.current, data: { 'status' => 'DRAFT' })
    approved = allocation_with
    create(:invitation, project_allocation: approved, member_invitation_id: '2', status: 'APPROVED', data: { 'status' => 'APPROVED' })
    submitted = allocation_with(paid_at: Time.current)
    create(:invitation, project_allocation: submitted, member_invitation_id: '3', status: 'PENDING', data: { 'status' => 'PENDING' })
    unflagged = allocation_with(project: create(:project, funding_rejected: nil))
    unflagged.log_event('payout_skipped', status: 'error', message: 'No valid payout method found')

    capture_io { @task.execute }

    closed = ProjectAllocationEvent.for_type('allocation_closed_unpaid')
    assert_equal [deleted.id, unflagged.id].sort, closed.pluck(:project_allocation_id).sort
    assert_equal 'DELETED', closed.find_by(project_allocation: deleted).metadata['payment_status']
    assert_equal 'No valid payout method found', closed.find_by(project_allocation: unflagged).message
  end

  test 'a pending attempt on an already completed allocation does not hold the close' do
    old = create(:allocation, fund: @fund, created_at: 2.months.ago, completed_at: 1.month.ago)
    legacy = create(:project_allocation, allocation: old, fund: @fund, amount_cents: 5000)
    legacy.log_event('proxy_expense_attempt', status: 'pending', metadata: { allocation_ids: [legacy.id] })

    assert_nothing_raised { capture_io { @task.execute } }
    assert @allocation.reload.completed_at
  end
end
