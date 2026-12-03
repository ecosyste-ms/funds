require 'test_helper'
require 'rake'

class CommittedFundsTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:run_allocations')
    @task = Rake::Task['funds:run_allocations']
    Allocation.any_instance.stubs(:send_invitations)
    @fund = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:project, keywords: ['testing'], registry_names: ['npm'], licenses: ['mit'], funding_rejected: false,
      repository: { 'archived' => false, 'license' => 'mit' },
      packages: [{ 'name' => 'example', 'registry' => { 'name' => 'npm' }, 'downloads' => 100, 'dependent_repos_count' => 10, 'dependent_packages_count' => 5 }],
      total_downloads: 100, total_dependent_repos: 10, total_dependent_packages: 5)
    @previous = create(:allocation, fund: @fund, year: 2020, month: 1, created_at: Time.zone.local(2020, 1, 1), completed_at: 1.year.ago)
    create(:transaction, fund: @fund, amount: 3000.0, net_amount: 3000.0)
  end

  def previous_allocation(amount_cents, **attrs)
    create(:project_allocation, fund: @fund, allocation: @previous, amount_cents: amount_cents, paid_at: 1.year.ago, **attrs)
  end

  def current_allocation
    @fund.allocations.find_by(year: Time.current.year, month: Time.current.month)
  end

  test 'money held by open expenses and pending attempts is left out of the next allocation' do
    grouped = [previous_allocation(10000), previous_allocation(20000)]
    create(:invitation, project_allocation: grouped.first, member_invitation_id: '1', status: 'APPROVED',
      data: { 'status' => 'APPROVED', 'aggregated_allocation_ids' => grouped.map(&:id) })
    drafted = previous_allocation(5000)
    create(:invitation, project_allocation: drafted, member_invitation_id: '2', status: 'DRAFT', data: { 'status' => 'DRAFT' })
    paid = previous_allocation(7000)
    create(:invitation, project_allocation: paid, member_invitation_id: '3', status: 'PAID', data: { 'status' => 'PAID' })
    deleted = previous_allocation(8000)
    create(:invitation, project_allocation: deleted, member_invitation_id: '4', status: 'DRAFT', deleted_at: 1.day.ago, data: { 'status' => 'DRAFT' })
    attempted = previous_allocation(4000, paid_at: nil)
    attempted.log_event('payout_attempt', status: 'pending', metadata: { kind: 'osc', allocation_ids: [attempted.id] })
    create(:invitation, project_allocation: previous_allocation(9000), member_invitation_id: nil)
    held = create(:allocation, fund: @fund, year: 2020, month: 2, created_at: Time.zone.local(2020, 2, 1))
    create(:project_allocation, fund: @fund, allocation: held, amount_cents: 6000, project: create(:project, funding_rejected: nil),
      funding_source: create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/example'))
    create(:project_allocation, fund: @fund, allocation: held, amount_cents: 3000, project: create(:project, funding_rejected: false))
    create(:project_allocation, fund: @fund, allocation: held, amount_cents: 1000, project: create(:project, funding_rejected: true))
    create(:project_allocation, fund: @fund, allocation: held, amount_cents: 2000, paid_at: 1.day.ago)

    assert_equal 45000, @fund.committed_cents
    @task.execute

    allocation = current_allocation
    assert_equal 300000, allocation.balance_cents
    assert_equal 45000, allocation.committed_cents
    assert_equal 255000, allocation.total_cents
  end

  test 'a fund whose commitments leave too little records the numbers on its skipped allocation' do
    held = previous_allocation(250000)
    create(:invitation, project_allocation: held, member_invitation_id: '1', status: 'PENDING', data: { 'status' => 'PENDING' })

    @task.execute

    allocation = current_allocation
    assert allocation.completed?
    assert_equal 0, allocation.total_cents
    assert_equal [300000, 250000], [allocation.balance_cents, allocation.committed_cents]
  end

  test 'a failed ledger import skips that fund and fails the task after the others allocate' do
    @fund.update!(opencollective_project_id: 'oc-project')
    other = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:allocation, fund: other, year: 2020, month: 1, created_at: Time.zone.local(2020, 1, 1), completed_at: 1.year.ago)
    create(:transaction, fund: other, amount: 2000.0, net_amount: 2000.0)
    Fund.any_instance.stubs(:sync_transactions).raises(Fund::TransactionImport::Error, 'HTTP 502')

    error = assert_raises(Fund::AllocationError) { @task.execute }

    assert_includes error.message, "#{@fund.slug}: Fund::TransactionImport::Error: HTTP 502"
    assert_nil current_allocation
    assert_equal 200000, other.allocations.find_by(year: Time.current.year, month: Time.current.month).total_cents
  end

  test 'any error in one fund is recorded and the other funds still allocate' do
    other = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:allocation, fund: other, year: 2020, month: 1, created_at: Time.zone.local(2020, 1, 1), completed_at: 1.year.ago)
    create(:transaction, fund: other, amount: 2000.0, net_amount: 2000.0)
    ineligible = create(:fund, primary_topic: nil, registry_name: nil, opencollective_project_id: 'oc-project')
    Fund.any_instance.expects(:sync_transactions).never
    broken_id = @fund.id
    original = Fund.instance_method(:allocate_to_projects)
    Fund.define_method(:allocate_to_projects) { |**kw| id == broken_id ? raise(NoMethodError, 'boom') : original.bind(self).call(**kw) }

    error = assert_raises(Fund::AllocationError) { @task.execute }

    assert_includes error.message, "#{@fund.slug}: NoMethodError: boom"
    assert_not_includes error.message, ineligible.slug
    assert_equal 200000, other.allocations.find_by(year: Time.current.year, month: Time.current.month).total_cents
  ensure
    Fund.define_method(:allocate_to_projects, original) if original
  end

  test 'each open expense is counted once at its Open Collective amount' do
    held = create(:allocation, fund: @fund, year: 2020, month: 2, created_at: Time.zone.local(2020, 2, 1))
    owner = create(:project_allocation, fund: @fund, allocation: held, amount_cents: 10000, paid_at: 1.day.ago)
    elsewhere = create(:project_allocation, fund: @fund, allocation: create(:allocation, fund: @fund, year: 2020, month: 3, created_at: Time.zone.local(2020, 3, 1)), amount_cents: 7000,
      funding_source: create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/elsewhere'))
    create(:invitation, project_allocation: owner, member_invitation_id: '10', status: 'APPROVED',
      data: { 'status' => 'APPROVED', 'amount' => 30000, 'aggregated_allocation_ids' => [owner.id, elsewhere.id] })
    create(:invitation, project_allocation: owner, member_invitation_id: '10', status: 'APPROVED', data: { 'status' => 'APPROVED', 'amount' => 30000 })
    unknown = previous_allocation(4000)
    create(:invitation, project_allocation: unknown, member_invitation_id: '11', status: nil, data: {})

    assert_equal 30000 + 4000 + 7000, @fund.committed_cents
  end

  test 'committed money is read before the ledger import' do
    paid = previous_allocation(20000)
    invitation = create(:invitation, project_allocation: paid, member_invitation_id: '1', status: 'APPROVED', data: { 'status' => 'APPROVED', 'amount' => 20000 })
    @fund.update!(opencollective_project_id: 'oc-project')
    Fund.any_instance.stubs(:sync_transactions).with do
      invitation.update!(status: 'PAID', data: { 'status' => 'PAID', 'amount' => 20000 })
      create(:transaction, fund: @fund, amount: -200.0, net_amount: -200.0, transaction_type: 'DEBIT')
      true
    end

    @task.execute

    allocation = current_allocation
    assert_equal [280000, 20000, 260000], [allocation.balance_cents, allocation.committed_cents, allocation.total_cents]
  end
end
