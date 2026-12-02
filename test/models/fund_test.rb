require "test_helper"
require "rake"

class FundTest < ActiveSupport::TestCase
  test 'project setup uploads the logo after an allowed redirect' do
    fund = create(:fund, github_url: 'https://github.com/example/project')
    stub_request(:get, 'https://github.com/example.png')
      .to_return(status: 302, headers: { 'Location' => 'https://avatars.githubusercontent.com/example.png' })
    stub_request(:get, 'https://avatars.githubusercontent.com/example.png').to_return(body: 'example-image-bytes')
    stub_request(:post, %r{/api/graphql/v2}).with { |req| req.body.include?('example-image-bytes') }
      .to_return(body: { data: { createProject: { id: 'oc-project' } } }.to_json)
    stub_request(:post, %r{/api/graphql/v2}).with { |req| req.body.include?('updateSocialLinks') }
      .to_return(body: { data: { updateSocialLinks: [] } }.to_json)

    fund.setup_opencollective_project
    assert_equal 'oc-project', fund.reload.opencollective_project_id
  end

  test 'project setup skips unsupported logo sources, off-host redirects and oversized images' do
    fund = create(:fund)
    redirect = 'https://explore-feed.github.com/topics/redirect.png'
    large = 'https://explore-feed.github.com/topics/large.png'
    stub_request(:get, redirect).to_return(status: 302, headers: { 'Location' => 'https://example.org/logo.png' })
    stub_request(:get, large).to_return(body: 'x' * (Fund::MAX_LOGO_BYTES + 1))
    [Rails.root.join('Gemfile').to_s, 'http://github.com/logo.png', redirect, large].each do |url|
      fund.topic_logo_url = url
      assert_nil fund.setup_opencollective_project
    end
    assert_not_requested :get, 'https://example.org/logo.png'
    assert_not_requested :post, %r{/api/graphql/v2}
  end

  test 'webhook registration creates and updates the same callback with a fund-scoped token' do
    fund = create(:fund, opencollective_project_id: 'oc-project')
    create_request = stub_request(:post, %r{/api/graphql/v2}).with do |req|
      body = JSON.parse(req.body)
      hook = body.dig('variables', 'webhook')
      body['query'].include?('createWebhook(') && hook.dig('account', 'id') == 'oc-project' && hook['webhookUrl'] == fund.webhook_url
    end.to_return(body: { data: { registration: { id: 'hook' } } }.to_json)
    update_request = stub_request(:post, %r{/api/graphql/v2}).with do |req|
      body = JSON.parse(req.body)
      hook = body.dig('variables', 'webhook')
      body['query'].include?('updateWebhook(') && hook['id'] == 'hook' && hook['webhookUrl'] == fund.webhook_url
    end.to_return(body: { data: { registration: { id: 'hook' } } }.to_json)

    fund.setup_webhook
    assert_equal 'hook', fund.reload.oc_webhook_id
    fund.setup_webhook
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:update_webhook_urls')
    task = Rake::Task['funds:update_webhook_urls']
    task.reenable
    task.invoke(fund.id)
    assert_requested create_request, times: 1
    assert_requested update_request, times: 1
  end

  test 'webhook updates stop on malformed JSON and resume at the reported fund' do
    first, failed, last = %w[first failed last].map do |name|
      create(:fund, opencollective_project_id: "project-#{name}", oc_webhook_id: "hook-#{name}")
    end
    updates = []
    stub_request(:post, %r{/api/graphql/v2}).to_return do |req|
      id = JSON.parse(req.body).dig('variables', 'webhook', 'id')
      updates << id
      body = id == failed.oc_webhook_id && updates.count(id) == 1 ? 'invalid JSON' : { data: { registration: { id: id } } }.to_json
      { status: 200, body: body }
    end
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:update_webhook_urls')
    task = Rake::Task['funds:update_webhook_urls']
    task.reenable

    error = assert_raises(RuntimeError) { task.invoke(first.id) }
    assert_equal "Could not update webhook for fund #{failed.id}", error.message
    assert_kind_of JSON::ParserError, error.cause
    assert_equal [first.oc_webhook_id, failed.oc_webhook_id], updates

    task.reenable
    task.invoke(failed.id)
    assert_equal [first.oc_webhook_id, failed.oc_webhook_id, failed.oc_webhook_id, last.oc_webhook_id], updates
  end

  {
    'topic' => { primary_topic: 'testing', registry_name: nil },
    'registry' => { primary_topic: nil, registry_name: 'npm' }
  }.each do |selection, attributes|
    test "#{selection} fund allocations exclude aliases and preserve their allocation history" do
      fund = create(:fund, **attributes)
      funding_source = create(:funding_source, url: 'https://opencollective.com/example', platform: 'opencollective.com')
      metadata = {
        keywords: ['testing'], registry_names: ['npm'], licenses: ['mit'],
        repository: { 'archived' => false, 'license' => 'mit' },
        packages: [{ 'name' => 'example', 'registry' => { 'name' => 'npm' },
          'downloads' => 100, 'dependent_repos_count' => 10, 'dependent_packages_count' => 5 }],
        total_downloads: 100, total_dependent_repos: 10, total_dependent_packages: 5,
        funding_links: [funding_source.url], funding_source: funding_source
      }
      canonical = create(:project, **metadata)
      project_alias = create(:project, **metadata, canonical_project: canonical)
      previous = create(:allocation, fund: fund, year: 2020, month: 1,
        created_at: Time.zone.local(2020, 1, 1), completed_at: 1.year.ago)
      historical_payment = create(:project_allocation, fund: fund, allocation: previous,
        project: project_alias, funding_source: funding_source, amount_cents: 7000, paid_at: 1.year.ago)
      create(:transaction, fund: fund, amount: 1000.0, net_amount: 1000.0)

      fund.allocate_to_projects

      allocation = fund.allocations.find_by!(year: Time.current.year, month: Time.current.month)
      assert_equal [canonical.id], allocation.project_allocations.pluck(:project_id)
      assert_equal [canonical.id], fund.possible_projects.pluck(:id)
      assert_equal [historical_payment.id], project_alias.project_allocations.pluck(:id)
      assert_equal 7000, historical_payment.reload.amount_cents
      assert historical_payment.paid_at.present?
    end
  end

  test 'possible_projects' do
    fund = Fund.create!(name: 'Test Fund', slug: 'test', 'registry_name': 'npm')

    project1 = Project.create!(url: 'https://github.com/base62/base62.js', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false }, total_dependent_repos: 1)
    project2 = Project.create!(url: 'https://github.com/base62/archived', registry_names: ['npm'], repository: { 'archived' => true }, total_dependent_repos: 1)
    project2 = Project.create!(url: 'https://github.com/base62/nolicense', registry_names: ['npm'], repository: { 'archived' => false }, total_dependent_repos: 1)

    assert_equal 3, fund.possible_projects.count
  end

  test 'possible project totals are calculated in one query' do
    fund = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:project, registry_names: ['npm'], total_downloads: 10, total_dependent_repos: 20, total_dependent_packages: 30)
    create(:project, registry_names: ['npm'], total_downloads: 1, total_dependent_repos: 2, total_dependent_packages: 3)
    create(:project, registry_names: ['npm'], funding_rejected: true, total_downloads: 100, total_dependent_repos: 100, total_dependent_packages: 100)
    create(:project, registry_names: ['other'], total_downloads: 100, total_dependent_repos: 100, total_dependent_packages: 100)

    queries = record_select_queries do
      assert_equal 11, fund.possible_project_downloads
      assert_equal 22, fund.possible_project_dependent_repos
      assert_equal 33, fund.possible_project_dependent_packages
      assert_equal 11, fund.possible_project_downloads
    end

    aggregate_queries = queries.select { |sql| sql.include?('SUM("projects"."total_downloads")') }
    assert_equal 1, aggregate_queries.length
  end

  test 'top funded projects are ranked without loading project allocations' do
    fund = create(:fund)
    other_fund = create(:fund)
    allocation = create(:allocation, fund: fund)
    other_allocation = create(:allocation, fund: other_fund)
    first_project = create(:project)
    second_project = create(:project)
    unpaid_project = create(:project)
    rejected_project = create(:project, funding_rejected: true)

    create(:project_allocation, fund: fund, allocation: allocation, project: first_project, amount_cents: 100, paid_at: Time.current)
    create(:project_allocation, fund: other_fund, allocation: other_allocation, project: first_project, amount_cents: 900, paid_at: Time.current)
    create(:project_allocation, fund: fund, allocation: allocation, project: second_project, amount_cents: 500, paid_at: Time.current)
    create(:project_allocation, fund: fund, allocation: allocation, project: unpaid_project, amount_cents: 2000, paid_at: nil)
    create(:project_allocation, fund: fund, allocation: allocation, project: rejected_project, amount_cents: 3000, paid_at: Time.current)

    projects = nil
    queries = record_select_queries do
      projects = fund.top_funded_projects.to_a
      projects.map(&:total_funded)
    end

    assert_equal [first_project, second_project], projects
    assert_equal [1000, 500], projects.map(&:total_funded)
    assert_equal 1, queries.length
  end

  test 'allocations with totals loads every allocation summary in one query' do
    fund = create(:fund)
    january = create(:allocation, fund: fund, year: 2026, month: 1, funded_projects_count: 2)
    february = create(:allocation, fund: fund, year: 2026, month: 2, funded_projects_count: 1)
    project = create(:project)

    create(:project_allocation, fund: fund, allocation: january, project: project, amount_cents: 100)
    create(:project_allocation, fund: fund, allocation: january, project: project, amount_cents: 250)
    create(:project_allocation, fund: fund, allocation: february, project: project, amount_cents: 500)

    allocations = nil
    queries = record_select_queries do
      allocations = fund.allocations_with_totals.to_a
      allocations.map { |allocation| [allocation.total_allocated_cents, allocation.projects_count] }
    end

    assert_equal [february, january], allocations
    assert_equal [500, 350], allocations.map(&:total_allocated_cents)
    assert_equal [1, 2], allocations.map(&:projects_count)
    assert_equal 1, queries.length
  end

  test 'registry names has a GIN index' do
    index = ActiveRecord::Base.connection.indexes(:projects).find { |candidate| candidate.columns == ['registry_names'] }

    assert_not_nil index
    assert_equal :gin, index.using
  end

  test 'update_stats stores donation totals and donor count from transactions' do
    fund = create(:fund)
    Transaction.create!(fund: fund, uuid: SecureRandom.uuid, transaction_type: 'CREDIT', account: 'alice', amount: 100.0, net_amount: 95.0)
    Transaction.create!(fund: fund, uuid: SecureRandom.uuid, transaction_type: 'CREDIT', account: 'alice', amount: 50.0, net_amount: 47.5)
    Transaction.create!(fund: fund, uuid: SecureRandom.uuid, transaction_type: 'CREDIT', account: 'bob', amount: 25.0, net_amount: 23.75)
    Transaction.create!(fund: fund, uuid: SecureRandom.uuid, transaction_type: 'DEBIT', account: 'payee', amount: -10.0, net_amount: -10.0)

    fund.update_stats

    assert_equal 17500, fund.total_donation_amount_cents
    assert_equal 175.0, fund.total_donation_amount
    assert_equal 2, fund.total_donors_count
    assert_equal 2, fund.total_donors
    assert_in_delta 156.25, fund.balance, 0.001
  end

  test 'update_stats stores completed allocations total from successful project allocations' do
    fund = create(:fund)
    project = create(:project, funding_rejected: false)
    completed = create(:allocation, fund: fund, completed_at: 1.day.ago)
    pending = create(:allocation, fund: fund, completed_at: nil)

    paid = create(:project_allocation, fund: fund, allocation: completed, project: project, amount_cents: 4000)
    create(:invitation, project_allocation: paid, data: { 'status' => 'PAID' })

    rejected = create(:project_allocation, fund: fund, allocation: completed, project: project, amount_cents: 1000)
    create(:invitation, project_allocation: rejected, data: { 'status' => 'REJECTED' })

    not_yet = create(:project_allocation, fund: fund, allocation: pending, project: project, amount_cents: 9999)
    create(:invitation, project_allocation: not_yet, data: { 'status' => 'PAID' })

    fund.update_stats

    assert_equal 4000, fund.completed_allocations_total_cents
    assert_equal 40.0, fund.completed_allocations_total
  end

  test 'search treats query as a literal in the order clause' do
    create(:fund, name: "d'Artagnan tools")
    exact = create(:fund, name: "d'Artagnan")

    results = Fund.search("d'Artagnan")

    assert_equal exact, results.first
    assert_equal 2, results.length
  end

  test 'search escapes LIKE wildcards in query' do
    create(:fund, name: 'Underscore')
    match = create(:fund, name: '100% Open')

    assert_equal [match], Fund.search('100%').to_a
    assert_empty Fund.search('Under_core')
  end

  test 'stat readers use stored columns without querying' do
    fund = create(:fund, total_donation_amount_cents: 12345, total_donors_count: 7, completed_allocations_total_cents: 6789)

    assert_equal 123.45, fund.total_donation_amount
    assert_equal 7, fund.total_donors
    assert_equal 67.89, fund.completed_allocations_total
  end

  test 'allocate_to_projects records a skipped allocation when balance is below minimum and fund has prior rounds' do
    freeze_time do
      fund = create(:fund, primary_topic: nil, registry_name: 'npm')
      create(:project, registry_names: ['npm'], funding_rejected: false, total_dependent_repos: 1)
      create(:allocation, fund: fund, year: 2020, month: 1, completed_at: 1.year.ago)
      create(:transaction, fund: fund, net_amount: 500.0)

      assert_difference -> { fund.allocations.count } do
        fund.allocate_to_projects
      end

      skipped = fund.allocations.order(:id).last
      assert_equal 0, skipped.total_cents
      assert_equal 0, skipped.funded_projects_count
      assert skipped.completed?
      assert_equal Time.zone.now.year, skipped.year
      assert_equal Time.zone.now.month, skipped.month
    end
  end

  test 'allocate_to_projects does not record a skipped allocation for funds with no prior rounds' do
    fund = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:project, registry_names: ['npm'], funding_rejected: false, total_dependent_repos: 1)
    create(:transaction, fund: fund, net_amount: 500.0)

    assert_no_difference -> { fund.allocations.count } do
      fund.allocate_to_projects
    end
  end

  test 'allocate_to_projects does nothing when an allocation already exists for the current month' do
    fund = create(:fund, primary_topic: nil, registry_name: 'npm')
    create(:project, registry_names: ['npm'], funding_rejected: false, total_dependent_repos: 1)
    create(:allocation, fund: fund, year: Time.zone.now.year, month: Time.zone.now.month, completed_at: 1.day.ago)

    assert_no_difference -> { fund.allocations.count } do
      fund.allocate_to_projects
    end
  end

  test 'allocate_to_projects returns quietly for funds with no topic or registry' do
    fund = create(:fund, primary_topic: nil, registry_name: nil)

    assert_nil fund.possible_projects
    assert_nothing_raised { fund.allocate_to_projects }
  end
end
