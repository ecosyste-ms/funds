require "test_helper"

class WebhooksControllerTest < ActionDispatch::IntegrationTest
  setup do
    SyncInviteWorker.clear
    SyncFundProjectWorker.clear
  end

  teardown do
    SyncInviteWorker.clear
    SyncFundProjectWorker.clear
  end

  test "unsigned deliveries and tokens issued for another purpose cannot enqueue work" do
    invitation = create(:invitation, member_invitation_id: '123')
    payload = { type: 'collective.expense.paid', data: { expense: { id: 123 } } }
    [webhooks_path, webhooks_path(token: 'invalid'), webhooks_path(token: invitation.fund.signed_id)].each do |url|
      post url, params: payload, as: :json
      assert_response :unauthorized
    end
    assert_empty SyncInviteWorker.jobs
  end

  test "a callback only refreshes its own fund and coalesces pending deliveries" do
    fund = create(:fund, opencollective_project: { 'legacyId' => 24 })
    other = create(:invitation, member_invitation_id: '123')
    post fund.webhook_url, params: { type: 'collective.expense.paid', data: { expense: { id: other.member_invitation_id } } }, as: :json
    assert_response :success
    assert_empty SyncInviteWorker.jobs

    post fund.webhook_url, params: { type: 'collective.edited', CollectiveId: 25 }, as: :json
    assert_empty SyncFundProjectWorker.jobs
    2.times { post fund.webhook_url, params: { type: 'collective.edited', CollectiveId: 24 }, as: :json }
    assert_equal [[fund.id]], SyncFundProjectWorker.jobs.map { |job| job['args'] }
  end

  test "paid expense webhook syncs status and displays payment" do
    project = create(:project, funding_rejected: false)
    project_allocation = create(:project_allocation, project: project, paid_at: Time.current)
    invitation = create(:invitation, project_allocation: project_allocation, member_invitation_id: '277913', status: 'APPROVED', data: {
      'id' => 'expense-id', 'status' => 'PENDING', 'draftKey' => 'draft-key',
      'aggregated_allocation_ids' => [project_allocation.id]
    })
    request = stub_request(:post, /graphql\/v2/).with { |req| JSON.parse(req.body).dig('variables', 'id') == '277913' }
      .to_return(body: { data: { expense: { id: 'expense-id', legacyId: 277913, status: 'PAID' } } }.to_json)

    2.times { post invitation.fund.webhook_url, params: { type: 'collective.expense.paid', data: { expense: { id: 277913 } } }, as: :json }

    assert_response :success
    assert_equal [[invitation.id]], SyncInviteWorker.jobs.map { |job| job['args'] }
    SyncInviteWorker.drain
    assert_requested request
    assert_equal 'PAID', invitation.reload.status
    assert_equal 'PAID', invitation[:status]
    assert_equal 'PAID', invitation.data['status']
    assert_equal 'draft-key', invitation.data['draftKey']
    assert_equal [project_allocation.id], invitation.data['aggregated_allocation_ids']
    assert_equal 'expense_synced', invitation.events.last.event_type

    get project_path(project)

    assert_response :success
    assert_select '.badge', text: 'Paid'
    assert_select 'a', text: '#277913'
    assert_select '.badge', text: 'Invitation Pending', count: 0
  end

  test "expense status changes schedule a sync" do
    invitation = create(:invitation, member_invitation_id: '277913')
    %w[updated approved unapproved rejected deleted unpaid processing scheduledForPayment reApprovalRequested error invite.declined].each do |event|
      SyncInviteWorker.clear
      post invitation.fund.webhook_url, params: { type: "collective.expense.#{event}", data: { expense: { id: 277913 } } }, as: :json
      assert_response :success
      assert_equal [[invitation.id]], SyncInviteWorker.jobs.map { |job| job['args'] }, event
    end
  end

  test "a deletion webhook marks a rejected expense deleted once" do
    invitation = create(:invitation, member_invitation_id: '277915', status: 'REJECTED', data: { 'id' => 'expense', 'status' => 'REJECTED' })
    stub_request(:post, /graphql\/v2/).to_return(body: { data: { expense: nil } }.to_json)

    2.times do
      post invitation.fund.webhook_url, params: { type: 'collective.expense.deleted', data: { expense: { id: 277915 } } }, as: :json
      assert_response :success
      SyncInviteWorker.drain
    end

    first_deleted_at = invitation.reload.deleted_at
    assert_equal 'DELETED', invitation.status
    assert_equal 1, invitation.events.for_type('expense_deleted').count
    assert_equal 'REJECTED', invitation.events.for_type('expense_deleted').sole.metadata['old_status']
    travel(1.day) { invitation.sync }
    assert_equal first_deleted_at, invitation.reload.deleted_at
  end

  test "shared expense webhook refreshes every member and the public funding totals" do
    fund = create(:fund)
    allocation = create(:allocation, fund: fund)
    first = create(:project_allocation, fund: fund, allocation: allocation, amount_cents: 1200)
    second = create(:project_allocation, fund: fund, allocation: allocation, amount_cents: 3400)
    unrelated = create(:project_allocation, fund: fund, allocation: create(:allocation, fund: fund))
    create(:invitation, project_allocation: second, status: 'DRAFT')
    create(:invitation, project_allocation: first, member_invitation_id: '277914', status: 'DRAFT',
      data: { 'aggregated_allocation_ids' => [first.id, second.id, unrelated.id] })
    request = stub_request(:post, /graphql\/v2/)
      .with { |req| JSON.parse(req.body).dig('variables', 'id') == '277914' }
      .to_return(body: { data: { expense: { id: 'shared-expense', legacyId: 277914, status: 'PAID' } } }.to_json)

    post fund.webhook_url, params: { type: 'collective.expense.paid', data: { expense: { id: 277914 } } }, as: :json
    assert_response :success
    SyncInviteWorker.drain
    assert_requested request
    assert first.reload.funded?
    assert second.reload.funded?
    assert_not unrelated.reload.funded?

    queries = record_select_queries do
      get api_v1_fund_projects_path(fund_slug: fund.slug)
    end
    assert_response :success
    assert_equal 2, response.parsed_body['funded_projects_count']
    assert_equal [12.0, 34.0], response.parsed_body['projects'].map { |row| row['allocated_amount']['value'] }.sort
    assert queries.none? { |sql| sql.include?('"invitations"') }, 'funding reads must use stored flags'

    stub_request(:post, /graphql\/v2/)
      .with { |req| JSON.parse(req.body).dig('variables', 'id') == '277914' }
      .to_return(body: { data: { expense: { id: 'shared-expense', legacyId: 277914, status: 'PENDING' } } }.to_json)
    post fund.webhook_url, params: { type: 'collective.expense.unapproved', data: { expense: { id: 277914 } } }, as: :json
    assert_response :success
    SyncInviteWorker.drain
    assert_not first.reload.funded?
    assert_not second.reload.funded?

    get api_v1_fund_projects_path(fund_slug: fund.slug)
    assert_response :success
    assert_equal 0, response.parsed_body['funded_projects_count']
    assert_empty response.parsed_body['projects']
  end

  test "missing and unknown expense ids do not sync a local invitation" do
    invitation = create(:invitation, member_invitation_id: nil)
    [{}, { data: {} }, { data: { expense: {} } }, { data: { expense: { id: 999999 } } }].each do |payload|
      post invitation.fund.webhook_url, params: payload.merge(type: 'collective.expense.paid'), as: :json
      assert_response :success
      assert_empty SyncInviteWorker.jobs
    end
  end
end
