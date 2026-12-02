require 'test_helper'
require 'rake'

class GithubSponsorsExportTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:payout')
    @task = Rake::Task['funds:payout']
    @source = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/Qix-')
    @vendor = create(:proxy_collective, name: @source.url, website: @source.url, payout_method: { type: 'OTHER' })
    @projects = [5897, 156912].map do |cents|
      fund = create(:fund)
      create(:project_allocation, allocation: create(:allocation, fund: fund), fund: fund,
        funding_source: @source, amount_cents: cents)
    end
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('processExpense') }
      .to_return(body: { data: { processExpense: { status: 'APPROVED' } } }.to_json)
  end

  test 'task publishes a stable CSV and expense manifest for a multi-fund sponsorship' do
    creates = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      args = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |p| p.fund.oc_project_slug == args.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING',
        amount: args.dig('expense', 'items', 0, 'amount'), currency: 'USD',
        account: args.fetch('account'), payee: { name: @vendor.name, slug: @vendor.slug } } } }.to_json }
    end
    travel_to(Date.current.beginning_of_month + 14.days) do
      assert_emails(1) { @task.execute }
      attachment = ActionMailer::Base.deliveries.last.attachments.sole
      assert_equal 'Qix-', JSON.parse(attachment.decoded).fetch('rows').sole.fetch('username')
      date = Date.current.iso8601
      path = github_sponsors_dated_admin_allocations_path(date: date, format: :csv)
      get path
      assert_response :success
      original = response.body.dup
      assert_equal [['Qix-', '1628']], CSV.parse(original, headers: true).map(&:fields)

      @projects.first.update!(amount_cents: 99999, funding_source: nil)
      @task.execute
      assert_requested creates, times: 2
      get path
      assert_equal original, response.body
      get github_sponsors_dated_admin_allocations_path(date: date, format: :json)
      row = response.parsed_body.fetch('rows').sole
      assert_equal 162809, row.fetch('amount_cents')
      assert_equal @projects.map(&:id).sort, row.fetch('expenses').pluck('expense_id').sort
      assert_equal @projects.map(&:id).sort, row.fetch('expenses').flat_map { |e| e.fetch('project_allocation_ids') }.sort
      get github_sponsors_history_admin_allocations_path(format: :csv)
      assert_includes CSV.parse(response.body), [date, 'Qix-', '1628']
    end
  end

  test 'an unapproved OC expense keeps its ID and leaves the allocation unpaid' do
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      args = JSON.parse(req.body).fetch('variables')
      { body: { data: { createExpense: { id: 'oc-id', legacyId: 35, status: 'PENDING', currency: 'USD',
        amount: args.dig('expense', 'items', 0, 'amount'), account: args.fetch('account'), payee: { name: @vendor.name } } } }.to_json }
    end
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('processExpense') }
      .to_return(body: { errors: [{ message: 'approval rejected' }] }.to_json)
    assert_no_emails do
      assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }
    end
    assert_equal 'PENDING', Invitation.find_by!(member_invitation_id: '35').status
    assert_empty ProjectAllocation.paid
    assert_nil GithubSponsorsExport.sole.csv_data
  end

  test 'a rejected expense withholds the upload on the first attempt and on retry' do
    creates = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }
      .to_return(body: { errors: [{ message: 'Expense rejected' }] }.to_json)
    assert_no_emails do
      assert_match(/Missing Open Collective expense/, assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }.message)
      assert_match(/requires reconciliation/, assert_raises(RuntimeError) { @task.execute }.message)
    end
    assert_match(/Missing Open Collective expense/, GithubSponsorsExport.sole.failure_reason)
    travel 1.day do
      assert_match(/Unfinished GitHub Sponsors payout/, assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }.message)
    end
    assert_requested creates, times: 2
    assert ProjectAllocationEvent.errors.exists?(event_type: 'payout_aggregated_proxy_collective')
    get github_sponsors_dated_admin_allocations_path(date: Date.current.iso8601, format: :csv)
    assert_response :not_found
  end
end
