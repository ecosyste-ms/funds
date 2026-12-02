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
      .to_return do |req|
        id = JSON.parse(req.body).dig('variables', 'expense', 'id')
        { body: { data: { processExpense: { id: id, status: 'APPROVED' } } }.to_json }
      end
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

  test 'retry after month-end resumes the original groups and leaves a completed receipt alone' do
    receipts = @projects.to_h do |pa|
      [pa.fund.oc_project_slug, { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING', amount: pa.amount_cents,
        currency: 'USD', account: { slug: pa.fund.oc_project_slug }, payee: { slug: @vendor.slug } }]
    end
    creates = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      account = JSON.parse(req.body).dig('variables', 'account', 'slug')
      { body: { data: { createExpense: receipts.fetch(account) } }.to_json }
    end
    failed = @projects.first
    receipt = receipts.fetch(failed.fund.oc_project_slug)
    approvals = stub_request(:post, /graphql\/v2/).with { |req|
      req.body.include?('processExpense') && JSON.parse(req.body).dig('variables', 'expense', 'id') == receipt[:id]
    }.to_timeout
    sync = stub_request(:post, /graphql\/v2/).with { |req|
      req.body.include?('expense(id:') && JSON.parse(req.body).dig('variables', 'id') == receipt[:legacyId].to_s
    }.to_return(body: { data: { expense: receipt.merge(status: 'SCHEDULED_FOR_PAYMENT') } }.to_json)

    travel_to(Date.new(2026, 11, 15).noon) do
      assert_no_emails { assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute } }
      assert_nil failed.reload.paid_at
      assert @projects.last.reload.paid_at
      assert_equal 1, GithubSponsorsExport.sole.receipts.size
    end
    close = Rake::Task['funds:complete_allocations']
    travel_to(Date.new(2026, 11, 28).noon) do
      unrelated = create(:allocation)
      assert_raises(GithubSponsorsExport::ReconciliationError) { close.execute }
      assert unrelated.reload.completed?
      @projects.each { |pa| refute pa.allocation.reload.completed? }
    end
    travel_to(Date.new(2026, 12, 1).noon) do
      assert_emails(1) { @task.execute }
      export = GithubSponsorsExport.sole
      assert_equal Date.new(2026, 11, 15), export.payout_date
      assert_equal @projects.map(&:id).sort, export.manifest[:rows].sole[:expenses].pluck(:expense_id).sort
      assert_nil export.failure_reason
      assert_equal 'github_sponsors-2026-11-15.json', ActionMailer::Base.deliveries.last.attachments.sole.filename
      close.execute
      @projects.each { |pa| assert pa.allocation.reload.completed? }
    end
    assert_requested creates, times: 2
    assert_requested approvals, times: 1
    assert_requested sync, times: 1
  end

  test 'a scheduled payout can finish an older export and pay newly opened allocations' do
    previous = Date.new(2026, 11, 15)
    current = previous.next_month
    past = @projects.first
    group = GithubSponsorsExport.plan_for(past.allocation, [past]).sole
    GithubSponsorsExport.create!(payout_date: previous, plan: { allocation_ids: [past.allocation_id], groups: [group] })
    creates = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      vars = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |project| project.fund.oc_project_slug == vars.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'APPROVED', amount: pa.amount_cents,
        currency: 'USD', account: vars.fetch('account'), payee: vars.dig('expense', 'payee') } } }.to_json }
    end
    travel_to(current.noon) do
      assert_emails(2) { @task.execute }
      assert_equal [previous, current], GithubSponsorsExport.order(:payout_date).pluck(:payout_date)
      assert_equal @projects.map(&:id), GithubSponsorsExport.order(:payout_date).map { |export| export.rows.sole[:expenses].sole[:expense_id] }
    end
    assert_requested creates, times: 2
  end

  test 'a receipt for a different vendor slug blocks approval and publication' do
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      account = JSON.parse(req.body).dig('variables', 'account')
      pa = @projects.find { |project| project.fund.oc_project_slug == account['slug'] }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING',
        amount: pa.amount_cents, currency: 'USD', account: account, payee: { name: @vendor.name, slug: 'another-vendor' } } } }.to_json }
    end
    approvals = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('processExpense') }
    assert_no_emails { assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute } }
    assert_not_requested approvals
    assert_nil GithubSponsorsExport.sole.csv_data
    assert_empty ProjectAllocation.paid
  end

  test 'case variants share one upload amount and retain both source IDs and expense IDs' do
    variant = create(:funding_source, platform: 'github.com', url: 'https://github.com/sponsors/qix-')
    create(:proxy_collective, name: variant.url, website: variant.url, payout_method: { type: 'OTHER' })
    @projects.last.update!(funding_source: variant)
    @projects.each { |pa| pa.update!(amount_cents: 199) }
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      vars = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |project| project.fund.oc_project_slug == vars.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'APPROVED', amount: 199,
        currency: 'USD', account: vars.fetch('account'), payee: vars.dig('expense', 'payee') } } }.to_json }
    end
    @task.execute
    export = GithubSponsorsExport.sole
    assert_equal [['Qix-', '3']], CSV.parse(export.csv_data, headers: true).map(&:fields)
    row = export.manifest[:rows].sole
    assert_equal 398, row[:amount_cents]
    assert_equal [@source.id, variant.id].sort, row[:expenses].pluck(:funding_source_id).sort
    assert_equal @projects.map(&:id).sort, row[:expenses].pluck(:expense_id).sort
  end

  test 'production requires authenticated access to the manifest and allows a public CSV download' do
    date = Date.current
    GithubSponsorsExport.create!(payout_date: date, plan: { groups: [], allocation_ids: [] }, csv_data: "header\n")
    Rails.env.stubs(:production?).returns(true)
    ENV.stubs(:[]).with('SIDEKIQ_USERNAME').returns('reviewer')
    ENV.stubs(:[]).with('SIDEKIQ_PASSWORD').returns('test-secret')
    get github_sponsors_dated_admin_allocations_path(date: date, format: :json)
    assert_response :unauthorized
    get github_sponsors_dated_admin_allocations_path(date: date, format: :csv)
    assert_response :success
    auth = ActionController::HttpAuthentication::Basic.encode_credentials('reviewer', 'test-secret')
    get github_sponsors_dated_admin_allocations_path(date: date, format: :json), headers: { 'Authorization' => auth }
    assert_response :success
    assert_equal [], response.parsed_body.fetch('rows')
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
      assert_match(/Missing Open Collective expense/, assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }.message)
    end
    assert_match(/Missing Open Collective expense/, GithubSponsorsExport.sole.failure_reason)
    travel 1.day do
      assert_match(/Missing Open Collective expense/, assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }.message)
    end
    assert_requested creates, times: 2
    assert ProjectAllocationEvent.errors.exists?(event_type: 'payout_aggregated_proxy_collective')
    get github_sponsors_dated_admin_allocations_path(date: Date.current.iso8601, format: :csv)
    assert_response :not_found
  end
end
