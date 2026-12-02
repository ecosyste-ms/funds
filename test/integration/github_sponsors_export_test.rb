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

  test 'a failed CSV email is retried daily until it is sent once' do
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      args = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |p| p.fund.oc_project_slug == args.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING',
        amount: args.dig('expense', 'items', 0, 'amount'), currency: 'USD',
        account: args.fetch('account'), payee: { slug: @vendor.slug } } } }.to_json }
    end
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:email_sponsors_csv')
    retry_task = Rake::Task['funds:email_sponsors_csv']
    old = GithubSponsorsExport.create!(payout_date: Date.new(2026, 10, 15), plan: { 'allocation_ids' => [], 'groups' => [] }, csv_data: 'old')

    ActionMailer::MessageDelivery.any_instance.stubs(:deliver_now).raises(Net::SMTPServerBusy, 'busy')
    error = assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }
    assert_match(/CSV email failed for #{Date.current.iso8601}: Net::SMTPServerBusy/, error.message)
    export = GithubSponsorsExport.find_by!(payout_date: Date.current)
    assert export.csv_data
    assert export.email_pending?
    assert_raises(GithubSponsorsExport::ReconciliationError) { retry_task.execute }
    assert_nil export.reload.email_attempted_at
    ActionMailer::MessageDelivery.any_instance.unstub(:deliver_now)
    published_at = export.manifest.fetch(:published_at)

    travel(1.day) { assert_emails(1) { retry_task.execute } }
    export.reload
    assert_not export.email_pending?
    assert export.emailed_at
    assert_nil export.email_attempted_at
    assert_equal published_at, export.manifest.fetch(:published_at)
    assert_nil old.reload.emailed_at
    assert_no_emails do
      retry_task.execute
      @task.execute
    end
  end

  test 'an interrupted CSV email is held until someone confirms it' do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:email_sponsors_csv')
    retry_task = Rake::Task['funds:email_sponsors_csv']
    attempted = Time.zone.local(2026, 12, 15, 12)
    export = GithubSponsorsExport.create!(payout_date: Date.new(2026, 12, 15), plan: { 'allocation_ids' => [], 'groups' => [] },
      csv_data: 'csv', email_pending: true, email_attempted_at: attempted)

    error = nil
    assert_no_emails { error = assert_raises(GithubSponsorsExport::ReconciliationError) { retry_task.execute } }

    assert_includes error.message, "2026-12-15: confirm whether the email sent at #{attempted.iso8601} arrived"
    assert export.reload.email_pending?
    export.update!(email_attempted_at: nil)
    assert_emails(1) { retry_task.execute }
  end

  test 'an unexpected error is recorded against its allocation and the rest of the payout still runs' do
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      args = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |p| p.fund.oc_project_slug == args.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING',
        amount: args.dig('expense', 'items', 0, 'amount'), currency: 'USD',
        account: args.fetch('account'), payee: { slug: @vendor.slug } } } }.to_json }
    end
    invites = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('draftExpenseAndInviteUser') }
      .to_return(body: { data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285877, status: 'DRAFT', draftKey: 'key' } } }.to_json)
    first = @projects.first
    osc = create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/example', collective: { 'host' => 'opensource' })
    broken = create(:project_allocation, allocation: first.allocation, fund: first.fund, funding_source: osc, amount_cents: 5000)
    invited = create(:project_allocation, allocation: first.allocation, fund: first.fund, funding_source: nil, amount_cents: 5000,
      project: create(:project, owner: { 'login' => 'example', 'email' => 'maintainer@example.com' }))
    ProjectAllocation.any_instance.stubs(:send_to_osc_collective).raises(NoMethodError, 'token secret-token in message')
    token = ENV['OPENCOLLECTIVE_TOKEN']
    ENV['OPENCOLLECTIVE_TOKEN'] = 'secret-token'

    error = nil
    assert_emails(2) { error = assert_raises(Allocation::PayoutIncomplete) { @task.execute } }
    assert_equal ['maintainer@example.com'], ActionMailer::Base.deliveries.find { |mail| mail.subject.start_with?('Payment details') }.to

    assert_includes error.message, "project allocations #{broken.id} raised NoMethodError"
    event = broken.events.errors.for_type('payout_failed').sole
    assert_equal 'NoMethodError: token [FILTERED] in message', event.message
    assert_equal 'NoMethodError', event.metadata['error_class']
    assert_nil broken.reload.paid_at
    assert_requested invites, times: 1
    assert invited.reload.paid_at
    assert @projects.all? { |pa| pa.reload.paid_at }
    export = GithubSponsorsExport.sole
    assert export.csv_data
    assert_equal error.message, export.failure_reason
  ensure
    ENV['OPENCOLLECTIVE_TOKEN'] = token
  end

  def stub_vendor_expenses
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }.to_return do |req|
      args = JSON.parse(req.body).fetch('variables')
      pa = @projects.find { |p| p.fund.oc_project_slug == args.dig('account', 'slug') }
      { body: { data: { createExpense: { id: pa.id.to_s, legacyId: pa.id, status: 'PENDING',
        amount: args.dig('expense', 'items', 0, 'amount'), currency: 'USD',
        account: args.fetch('account'), payee: { slug: @vendor.slug } } } }.to_json }
    end
  end

  def osc_allocation_in(project)
    osc = create(:funding_source, platform: 'opencollective.com', url: 'https://opencollective.com/example', collective: { 'host' => 'opensource' })
    create(:project_allocation, allocation: project.allocation, fund: project.fund, funding_source: osc, amount_cents: 5000)
  end

  test 'a published export retries its failed payouts until they succeed or the allocation closes' do
    stub_vendor_expenses
    broken = osc_allocation_in(@projects.first)
    ProjectAllocation.any_instance.stubs(:send_to_osc_collective).raises(NoMethodError, 'boom')
    assert_raises(Allocation::PayoutIncomplete) { @task.execute }
    export = GithubSponsorsExport.sole
    assert export.csv_data
    assert_match(/#{broken.id} raised NoMethodError/, export.failure_reason)
    ProjectAllocation.any_instance.unstub(:send_to_osc_collective)
    order = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createOrder') }
      .to_return(body: { data: { createOrder: { order: { id: 'order-id', status: 'PAID', amount: { value: 50.0, currency: 'USD' } } } } }.to_json)
    published_at = export.manifest.fetch(:published_at)

    travel(1.day) { @task.execute }

    assert_requested order, times: 1
    assert broken.reload.paid_at
    assert_nil export.reload.failure_reason
    assert_equal published_at, export.manifest.fetch(:published_at)
  end

  test 'a completed allocation is left out when a published export is resumed' do
    stub_vendor_expenses
    broken = osc_allocation_in(@projects.first)
    ProjectAllocation.any_instance.stubs(:send_to_osc_collective).raises(NoMethodError, 'boom')
    assert_raises(Allocation::PayoutIncomplete) { @task.execute }
    ProjectAllocation.any_instance.unstub(:send_to_osc_collective)
    broken.allocation.update!(completed_at: Time.current)
    order = stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createOrder') }

    @task.execute

    assert_not_requested order
    assert_nil broken.reload.paid_at
    assert_nil GithubSponsorsExport.sole.failure_reason
  end

  test 'a group whose transaction rolls back leaves no receipt on the export' do
    pa = @projects.first
    export = GithubSponsorsExport.create!(payout_date: Date.current, plan: { 'allocation_ids' => [pa.allocation_id], 'groups' => [] })
    expense = create(:invitation, project_allocation: pa, member_invitation_id: pa.id.to_s, status: 'APPROVED',
      data: { 'legacyId' => pa.id, 'currency' => 'USD', 'amount' => pa.amount_cents, 'status' => 'APPROVED',
        'account' => { 'slug' => pa.fund.oc_project_slug }, 'payee' => { 'slug' => @vendor.slug }, 'aggregated_allocation_ids' => [pa.id] })
    pa.stubs(:send_aggregated_proxy_payout).returns(expense)
    pa.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(pa))

    assert_raises(ActiveRecord::RecordInvalid) { pa.allocation.pay_proxy_group([pa], pa.amount_cents, export: export) }

    assert_empty export.receipts
    assert_empty export.reload.receipts
  end

  test 'a blocked publication reports the other failures from the run' do
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('createExpense') }
      .to_return(body: { errors: [{ message: 'Expense rejected' }] }.to_json)
    broken = osc_allocation_in(@projects.first)
    ProjectAllocation.any_instance.stubs(:send_to_osc_collective).raises(NoMethodError, 'boom')

    error = assert_raises(GithubSponsorsExport::ReconciliationError) { @task.execute }

    assert_match(/Missing Open Collective expense/, error.message)
    assert_match(/#{broken.id} raised NoMethodError/, error.message)
    reason = GithubSponsorsExport.sole.failure_reason
    assert_match(/Missing Open Collective expense/, reason)
    assert_match(/#{broken.id} raised NoMethodError/, reason)
  end

  test 'a proxy group that cannot be totalled is recorded and later groups still pay' do
    stub_vendor_expenses
    patreon = create(:funding_source, platform: 'patreon.com', url: 'https://patreon.com/example')
    broken = create(:project_allocation, allocation: @projects.first.allocation, fund: @projects.first.fund, funding_source: patreon, amount_cents: nil)

    error = assert_raises(Allocation::PayoutIncomplete) { @task.execute }

    assert_includes error.message, "project allocations #{broken.id} raised TypeError"
    assert broken.events.errors.for_type('payout_failed').exists?
    assert @projects.all? { |pa| pa.reload.paid_at }
  end
end
