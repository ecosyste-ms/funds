require "test_helper"

class AllocationTest < ActiveSupport::TestCase
  def setup
    @fund = Fund.create!(name: 'Test Fund', slug: 'test', registry_name: 'npm')

    @project1 = Project.create!(url: 'https://github.com/base62/base62.js', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false })
    @project1.stubs(:downloads).returns(200)
    @project1.stubs(:dependent_repos).returns(100)
    @project1.stubs(:dependent_packages).returns(100)

    @project2 = Project.create!(url: 'https://github.com/reduxjs/redux', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false })
    @project2.stubs(:downloads).returns(300)
    @project2.stubs(:dependent_repos).returns(100)
    @project2.stubs(:dependent_packages).returns(100)

    @project3 = Project.create!(url: 'https://github.com/expressjs/express', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false })
    @project3.stubs(:downloads).returns(100)
    @project3.stubs(:dependent_repos).returns(100)
    @project3.stubs(:dependent_packages).returns(100)

    @allocation = Allocation.create!(fund_id: @fund.id, year: Time.zone.now.year, month: Time.zone.now.month, total_cents: 100_000)
  end

  test 'fetch_project_metrics returns normalized metrics' do
    metrics, maxs = @allocation.fetch_project_metrics([@project1, @project2, @project3])
    
    assert_equal 3, metrics.size
    assert metrics.first.key?(:project_id)
    assert metrics.first.key?(:downloads)
    assert metrics.first.key?(:dependent_repos)
    assert metrics.first.key?(:dependent_packages)
  end

  test 'calculate_scores computes correct scores' do
    weights = { downloads: 0.5, dependent_repos: 0.3, dependent_packages: 0.2 }
    normalized_metrics, _ = @allocation.fetch_project_metrics([@project1, @project2, @project3])
    scores, total_score = @allocation.calculate_scores(normalized_metrics, weights)

    assert_equal 3, scores.size
    assert total_score.positive?, 'Total score should be greater than zero'
    assert scores.all? { |s| s[:score] >= 0 }, 'All scores should be non-negative'
  end

  test 'allocate_funds_evenly distributes funds correctly' do
    scores = [
      { project_id: 1, score: 10 },
      { project_id: 2, score: 10 },
      { project_id: 3, score: 10 }
    ]

    allocations = @allocation.allocate_funds_evenly(scores)

    assert_equal 3, allocations.size
    assert allocations.all? { |a| a[:allocation] == 100_000 / 3 }
  end

  test 'allocate_funds_by_score distributes funds proportionally' do
    scores = [
      { project_id: 1, score: 10 },
      { project_id: 2, score: 30 },
      { project_id: 3, score: 60 }
    ]

    
    total_cents = 30000
    total_score = scores.sum { |s| s[:score] }
  
    allocations, total_allocated, leftover_funds = @allocation.allocate_funds_by_score(scores, total_score)
  
    assert allocations.any?, "Expected allocations to be assigned"
    assert_in_delta total_cents, total_allocated, 100, "Total allocated is incorrect"
  end

  test 'distribute_leftover_funds assigns remainder to first project' do
      
    scores = [
      { project_id: 1, score: 20, funding_source_id: nil },
      { project_id: 2, score: 20, funding_source_id: nil },
      { project_id: 3, score: 20, funding_source_id: nil }
    ]

    allocations = [
      { project_id: 1, allocation: 33_333 },
      { project_id: 2, allocation: 33_333 },
      { project_id: 3, allocation: 33_333 }
    ]

    @allocation.stubs(:total_cents).returns(100_000)
    @allocation.distribute_leftover_funds(allocations, scores)

    assert_equal 33_333, allocations.first[:allocation]
    assert_equal 33_333, allocations[1][:allocation]
    assert_equal 33_333, allocations[2][:allocation]
  end

  test 'save_project_allocations persists correct allocations' do
    allocations = [
      { project_id: @project1.id, allocation: 40_000, score: 0.4, funding_source_id: 1 },
      { project_id: @project2.id, allocation: 30_000, score: 0.3, funding_source_id: 1 },
      { project_id: @project3.id, allocation: 30_000, score: 0.3, funding_source_id: 1 }
    ]

    @allocation.save_project_allocations(allocations, 5000, {}, {})

    assert_equal 3, ProjectAllocation.count
    assert_equal 40_000, ProjectAllocation.find_by(project_id: @project1.id).amount_cents
  end

  test 'projects whose funding source is on an unapproved platform are allocated without it and invited by email' do
    polar = create(:funding_source, platform: 'polar.sh', url: 'https://polar.sh/redux')
    @project2.update!(funding_source: polar, owner: { 'login' => 'reduxjs', 'email' => 'maintainer@example.com' })
    liberapay = create(:funding_source, platform: 'liberapay.com', url: 'https://liberapay.com/express')
    allocations = [
      { project_id: @project2.id, allocation: 30_000, score: 0.3, funding_source_id: polar.id },
      { project_id: @project3.id, allocation: 30_000, score: 0.3, funding_source_id: liberapay.id }
    ]

    @allocation.save_project_allocations(allocations, 5000, {}, {})

    unapproved = ProjectAllocation.find_by(project_id: @project2.id)
    assert_nil unapproved.funding_source_id
    assert_equal liberapay.id, ProjectAllocation.find_by(project_id: @project3.id).funding_source_id
    assert_equal 'Email invite: maintainer@example.com', unapproved.reload.payout_method_name
  end

  test 'payout creates one expense per funding source for proxy collectives, not one per project' do
    funding_source = FundingSource.create!(
      url: 'https://github.com/sponsors/dtolnay',
      platform: 'github.com'
    )

    project1 = Project.create!(
      url: 'https://github.com/dtolnay/syn',
      name: '日本語' * 35,
      licenses: ['mit'],
      registry_names: ['crates.io'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'dtolnay@example.com' }
    )

    project2 = Project.create!(
      url: 'https://github.com/dtolnay/serde',
      name: 'serde' * 20,
      licenses: ['mit'],
      registry_names: ['crates.io'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'dtolnay@example.com' }
    )

    project3 = Project.create!(
      url: 'https://github.com/dtolnay/anyhow',
      name: 'anyhow' * 16,
      licenses: ['mit'],
      registry_names: ['crates.io'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'dtolnay@example.com' }
    )

    pa1 = ProjectAllocation.create!(allocation: @allocation, project: project1, fund: @fund, funding_source: funding_source, amount_cents: 20000, score: 0.3)
    pa2 = ProjectAllocation.create!(allocation: @allocation, project: project2, fund: @fund, funding_source: funding_source, amount_cents: 20000, score: 0.3)
    pa3 = ProjectAllocation.create!(allocation: @allocation, project: project3, fund: @fund, funding_source: funding_source, amount_cents: 19900, score: 0.3)

    proxy_collective = ProxyCollective.create!(
      slug: 'esf-github-sponsors-dtolnay',
      name: 'https://github.com/sponsors/dtolnay',
      website: 'https://github.com/sponsors/dtolnay'
    )

    ProxyCollective.stubs(:find_or_create_by_website).returns(proxy_collective)
    proxy_collective.stubs(:set_payout_method).returns(true)

    expense_requests = []
    stub_request(:post, /opencollective/).to_return do |request|
      body = JSON.parse(request.body)
      expense_requests << body
      if body['query'].include?('createExpense')
        {
          status: 200,
          body: { data: { createExpense: { id: '1', legacyId: 789, status: 'APPROVED', amount: 59900, currency: 'USD', description: 'test', draftKey: 'abc', payee: { slug: proxy_collective.slug } } } }.to_json,
          headers: { 'Content-Type' => 'application/json' }
        }
      else
        assert_equal 'APPROVED', Invitation.find_by!(member_invitation_id: '789')[:status]
        {
          status: 200,
          body: { data: { processExpense: { id: '1', status: 'APPROVED' } } }.to_json,
          headers: { 'Content-Type' => 'application/json' }
        }
      end
    end

    @allocation.payout

    create_expense_calls = expense_requests.select { |r| r['query'].include?('createExpense') }
    assert_equal 1, create_expense_calls.length, "Expected 1 aggregated expense but got #{create_expense_calls.length} individual ones"

    expense = create_expense_calls.first['variables']['expense']
    assert_operator expense['description'].bytesize, :<=, 255
    assert_predicate expense['description'], :valid_encoding?
    assert expense['description'].start_with?(@fund.name)
    assert expense['description'].end_with?('…')
    assert_equal expense['longDescription'], expense['items'].first['description']
    assert_includes expense['longDescription'], proxy_collective.website
    assert expense['longDescription'].end_with?(@fund.name)
    [project1, project2, project3].each { |project| assert_includes expense['longDescription'], project.name }

    total_amount = expense['items'].sum { |i| i['amount'] }
    assert_equal 59900, total_amount, "Expected aggregated amount of 59900 cents"
  end

  test 'github_sponsors_csv_export excludes maintainers below funding source minimum' do
    above_minimum_fs = FundingSource.create!(
      url: 'https://github.com/sponsors/dtolnay',
      platform: 'github.com',
      github_sponsors: { 'minimum_sponsorship_amount' => 100 }
    )

    below_minimum_fs = FundingSource.create!(
      url: 'https://github.com/sponsors/cowtowncoder',
      platform: 'github.com',
      github_sponsors: { 'minimum_sponsorship_amount' => 100 }
    )

    project1 = Project.create!(url: 'https://github.com/dtolnay/serde', name: 'serde', licenses: ['mit'], registry_names: ['crates.io'], repository: { 'archived' => false }, funding_source: above_minimum_fs)
    project2 = Project.create!(url: 'https://github.com/dtolnay/syn', name: 'syn', licenses: ['mit'], registry_names: ['crates.io'], repository: { 'archived' => false }, funding_source: above_minimum_fs)
    project3 = Project.create!(url: 'https://github.com/cowtowncoder/jackson', name: 'jackson', licenses: ['apache'], registry_names: ['maven'], repository: { 'archived' => false }, funding_source: below_minimum_fs)

    # dtolnay: two projects totaling $120 (above $100 minimum)
    ProjectAllocation.create!(allocation: @allocation, project: project1, fund: @fund, funding_source: above_minimum_fs, amount_cents: 7000, score: 0.3)
    ProjectAllocation.create!(allocation: @allocation, project: project2, fund: @fund, funding_source: above_minimum_fs, amount_cents: 5000, score: 0.3)

    # cowtowncoder: one project at $50 (below $100 minimum)
    ProjectAllocation.create!(allocation: @allocation, project: project3, fund: @fund, funding_source: below_minimum_fs, amount_cents: 5000, score: 0.3)

    csv = @allocation.github_sponsors_csv_export
    lines = csv.lines.map(&:strip)

    assert lines.any? { |l| l.include?('dtolnay') }, "Expected dtolnay in CSV"
    refute lines.any? { |l| l.include?('cowtowncoder') }, "Expected cowtowncoder excluded from CSV (below minimum)"
  end

  test 'not_completed_as_of returns allocations pending at the given time' do
    may = Allocation.create!(fund_id: @fund.id, year: 2025, month: 5, total_cents: 1000, created_at: Time.utc(2025, 5, 1), completed_at: Time.utc(2025, 5, 28))
    june = Allocation.create!(fund_id: @fund.id, year: 2025, month: 6, total_cents: 1000, created_at: Time.utc(2025, 6, 1), completed_at: Time.utc(2025, 6, 28))
    lingering = Allocation.create!(fund_id: @fund.id, year: 2025, month: 4, total_cents: 1000, created_at: Time.utc(2025, 4, 1))

    may_snapshot = Allocation.not_completed_as_of(Time.utc(2025, 5, 15, 12))
    assert_includes may_snapshot, may
    assert_includes may_snapshot, lingering
    refute_includes may_snapshot, june

    june_snapshot = Allocation.not_completed_as_of(Time.utc(2025, 6, 15, 12))
    refute_includes june_snapshot, may
    assert_includes june_snapshot, june
    assert_includes june_snapshot, lingering
  end

  test 'github_sponsors_csv_export_history includes rows per export date with fractional dollars' do
    fs = FundingSource.create!(url: 'https://github.com/sponsors/dtolnay', platform: 'github.com', github_sponsors: {})
    project = Project.create!(url: 'https://github.com/dtolnay/serde', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false }, funding_source: fs)

    may = Allocation.create!(fund_id: @fund.id, year: 2025, month: 5, total_cents: 1000, created_at: Time.utc(2025, 5, 1), completed_at: Time.utc(2025, 5, 28))
    ProjectAllocation.create!(allocation: may, project: project, fund: @fund, funding_source: fs, amount_cents: 7050, score: 0.5)

    csv = Allocation.github_sponsors_csv_export_history
    lines = csv.lines.map(&:strip)

    assert_equal 'Export date,Maintainer username,Sponsorship amount in USD', lines.first
    assert_includes lines, '2025-05-15,dtolnay,70'
    refute lines.any? { |l| l.start_with?('2025-06-15') }, "Expected no rows after allocation completed"
  end

  test 'github_sponsors_csv_export rounds down to whole dollars for github bulk upload' do
    fs = FundingSource.create!(url: 'https://github.com/sponsors/dtolnay', platform: 'github.com', github_sponsors: {})
    project = Project.create!(url: 'https://github.com/dtolnay/serde', licenses: ['mit'], registry_names: ['npm'], repository: { 'archived' => false }, funding_source: fs)
    ProjectAllocation.create!(allocation: @allocation, project: project, fund: @fund, funding_source: fs, amount_cents: 7050, score: 0.5)

    csv = Allocation.github_sponsors_csv_export([@allocation])

    assert_includes csv, "dtolnay,70\n"
  end

  test 'payout_proxy_collectives groups allocations by funding source' do
    funding_source = FundingSource.create!(
      url: 'https://github.com/sponsors/testuser',
      platform: 'github.com',
      github_sponsors: { 'minimum_sponsorship_amount' => 100 }
    )

    project1 = Project.create!(
      url: 'https://github.com/test/project1',
      licenses: ['mit'],
      registry_names: ['npm'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'test@example.com' }
    )

    project2 = Project.create!(
      url: 'https://github.com/test/project2',
      licenses: ['mit'],
      registry_names: ['npm'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'test@example.com' }
    )

    # Each allocation is $50 (below $100 minimum), but together they're $100
    pa1 = ProjectAllocation.create!(
      allocation: @allocation,
      project: project1,
      fund: @fund,
      funding_source: funding_source,
      amount_cents: 5000,
      score: 0.5
    )

    pa2 = ProjectAllocation.create!(
      allocation: @allocation,
      project: project2,
      fund: @fund,
      funding_source: funding_source,
      amount_cents: 5000,
      score: 0.5
    )

    # Verify they're grouped together
    proxy_allocations = @allocation.project_allocations.includes(:funding_source, :project)
      .select(&:is_proxy_collective?)
      .reject(&:paid?)
      .reject(&:funding_rejected?)

    grouped = proxy_allocations.group_by(&:funding_source_id)

    assert_equal 1, grouped.keys.length
    assert_equal 2, grouped[funding_source.id].length
    assert_equal 10000, grouped[funding_source.id].sum(&:amount_cents)
  end

  test 'payout_proxy_collectives falls back to email when aggregated total still below minimum' do
    funding_source = FundingSource.create!(
      url: 'https://github.com/sponsors/testuser',
      platform: 'github.com',
      github_sponsors: { 'minimum_sponsorship_amount' => 200 }
    )

    project1 = Project.create!(
      url: 'https://github.com/test/project1',
      licenses: ['mit'],
      registry_names: ['npm'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'test@example.com' }
    )

    project2 = Project.create!(
      url: 'https://github.com/test/project2',
      licenses: ['mit'],
      registry_names: ['npm'],
      repository: { 'archived' => false },
      funding_source: funding_source,
      owner: { 'email' => 'test@example.com' }
    )

    # Each allocation is $50, total is $100, but minimum is $200
    pa1 = ProjectAllocation.create!(
      allocation: @allocation,
      project: project1,
      fund: @fund,
      funding_source: funding_source,
      amount_cents: 5000,
      score: 0.5
    )

    pa2 = ProjectAllocation.create!(
      allocation: @allocation,
      project: project2,
      fund: @fund,
      funding_source: funding_source,
      amount_cents: 5000,
      score: 0.5
    )

    # Stub the OC API call for email fallback
    stub_request(:post, /opencollective/).to_return(
      status: 200,
      body: { data: { draftExpenseAndInviteUser: { id: '123', legacyId: 456, status: 'DRAFT', draftKey: 'abc' } } }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )

    @allocation.payout_proxy_collectives

    # Should have logged payout_skipped events with fallback message for each allocation
    pa1.reload
    pa2.reload

    event1 = pa1.events.find_by(event_type: 'payout_skipped')
    event2 = pa2.events.find_by(event_type: 'payout_skipped')

    assert_not_nil event1
    assert_not_nil event2
    assert_match(/Aggregated total below minimum/, event1.message)
    assert_equal 10000, event1.metadata['aggregated_total_cents']
    assert_equal 20000, event1.metadata['minimum_cents']
  end
end
