require "test_helper"

class ProjectTest < ActiveSupport::TestCase
  test 'funding selection and GitHub sponsor mapping use the URL host and account path' do
    FundingSource.stubs(:github_sponsors_logins).returns(['listed'])
    FundingSource.instance_variable_set(:@open_collective_github_sponsors_mapping, nil)
    stub_request(:get, %r{/github-sponsors/csv-import-mapping.json}).to_return(body: { 'Listed' => 'mapped' }.to_json)
    custom = 'https://example.org/github.com/sponsors/listed'
    sponsor = 'https://GitHub.com/sponsors/Listed/?ref=project'
    project = create(:project, repository: { 'metadata' => { 'funding' => { 'custom' => [
      custom, 'https://github.com/listed', 'https://github.com/sponsors/listed/extra', sponsor
    ] } } }, readme: 'https://example.org/opencollective.com/other')

    project.set_funding_links
    assert_equal [custom, sponsor], project.reload.funding_links
    assert_equal sponsor, project.stored_preferred_funding_link
    assert_equal 'https://opencollective.com/mapped', project.preferred_funding_link

    project.update!(funding_links: [custom])
    assert_equal custom, project.preferred_funding_link
  ensure
    FundingSource.instance_variable_set(:@open_collective_github_sponsors_mapping, nil)
  end

  test 'fetch_packages stores only the package fields the app reads' do
    project = create(:project, url: 'https://github.com/example/project')
    stub_request(:get, "#{project.packages_url}&page=1").to_return(body: [{
      'id' => 1, 'name' => 'example', 'ecosystem' => 'npm', 'downloads' => 5,
      'registry' => { 'name' => 'npmjs.org', 'packages_count' => 9 },
      'metadata' => { 'funding' => 'https://opencollective.com/example', 'dist' => { 'size' => 1 } },
      'maintainers' => [{ 'login' => 'someone' }],
      'repo_metadata' => { 'tags' => ['v1'] }, 'issue_metadata' => { 'issues_count' => 3 }, 'versions_url' => 'https://example.org'
    }].to_json)

    project.fetch_packages

    assert_equal [{
      'id' => 1, 'name' => 'example', 'ecosystem' => 'npm', 'downloads' => 5,
      'registry' => { 'name' => 'npmjs.org' },
      'metadata' => { 'funding' => 'https://opencollective.com/example' },
      'maintainers' => [{ 'login' => 'someone' }]
    }], project.reload.packages
  end

  test 'combine_keywords merges repository topics with package keywords' do
    project = create(:project, repository: { 'topics' => ['Parsing'] },
      packages: [{ 'keywords_array' => %w[parsing ruby] }, { 'keywords_array' => nil }, {}, { 'keywords_array' => ['ast', ''] }])

    project.combine_keywords

    assert_equal %w[Parsing ruby ast], project.reload.keywords
  end

  test 'fetch_repository drops the scorecard, tags and unused host fields' do
    project = create(:project, url: 'https://github.com/example/project')
    stub_request(:get, project.repos_api_url).to_return(body: {
      'full_name' => 'example/project', 'host' => { 'name' => 'GitHub', 'repositories_count' => 9 },
      'scorecard' => { 'score' => 5 }, 'tags' => ['v1'], 'metadata' => { 'files' => {} }
    }.to_json)

    project.fetch_repository

    assert_equal({ 'full_name' => 'example/project', 'host' => { 'name' => 'GitHub' }, 'metadata' => { 'files' => {} } },
      project.reload.repository)
  end

  test 'trim_stored_json rewrites existing rows and leaves trimmed rows untouched' do
    large = create(:project,
      packages: [{ 'name' => 'example', 'registry' => { 'name' => 'npmjs.org', 'url' => 'https://npmjs.org' }, 'repo_metadata' => { 'tags' => ['v1'] } }],
      repository: { 'full_name' => 'example/project', 'scorecard' => { 'score' => 5 } })
    trimmed = create(:project, packages: [{ 'name' => 'other', 'registry' => { 'name' => 'npmjs.org' } }], repository: { 'full_name' => 'example/other' })
    empty = create(:project, packages: nil, repository: nil)
    updated_at = trimmed.reload.updated_at

    Project.trim_stored_json

    assert_equal [{ 'name' => 'example', 'registry' => { 'name' => 'npmjs.org' } }], large.reload.packages
    assert_equal({ 'full_name' => 'example/project' }, large.repository)
    assert_equal [{ 'name' => 'other', 'registry' => { 'name' => 'npmjs.org' } }], trimmed.reload.packages
    assert_equal updated_at, trimmed.updated_at
    assert_nil empty.reload.packages
    assert_nil empty.repository
  end

  test 'package funding links tolerate absent metadata and preserve supported funding formats' do
    project = build(:project, packages: [
      { 'metadata' => nil },
      {},
      { 'metadata' => {} },
      { 'metadata' => { 'funding' => nil } },
      { 'metadata' => { 'funding' => 'https://opencollective.com/example' } },
      { 'metadata' => { 'funding' => { 'url' => 'https://patreon.com/example' } } },
      { 'metadata' => { 'funding' => ['https://opencollective.com/example', { 'url' => 'https://ko-fi.com/example' }] } }
    ])

    assert_equal ['https://opencollective.com/example', 'https://patreon.com/example', 'https://ko-fi.com/example'], project.package_funding_links
  end

  test 'sync stores funding links, dropping github sponsors accounts without a listing' do
    FundingSource.instance_variable_set(:@github_sponsors_logins, nil)
    project = create(:project, url: 'https://github.com/example/synced', repository: {
      'topics' => [],
      'metadata' => { 'funding' => { 'github' => ['listed', 'unlisted'], 'patreon' => 'synced' } }
    })
    stub_request(:any, /.*/).to_return(status: 404)
    stub_request(:get, project.url).to_return(status: 200)
    stub_request(:get, 'https://sponsors.ecosyste.ms/api/v1/accounts/sponsor_logins').to_return(status: 200, body: ['listed'].to_json)

    project.sync

    assert_equal ['https://github.com/sponsors/listed', 'https://patreon.com/synced'], project.reload.funding_links.sort
    assert_equal 'https://github.com/sponsors/listed', project.funding_source.url
  ensure
    FundingSource.instance_variable_set(:@github_sponsors_logins, nil)
  end

  test 'sync keeps stored funding links when the sponsor list fetch fails' do
    FundingSource.instance_variable_set(:@github_sponsors_logins, nil)
    project = create(:project, url: 'https://github.com/example/failed-fetch', funding_links: ['https://github.com/sponsors/listed'], repository: {
      'topics' => [],
      'metadata' => { 'funding' => { 'github' => 'listed' } }
    })
    stub_request(:any, /.*/).to_return(status: 404)
    stub_request(:get, project.url).to_return(status: 200)
    stub_request(:get, 'https://sponsors.ecosyste.ms/api/v1/accounts/sponsor_logins').to_return(status: 500)

    assert_raises(RuntimeError) { project.sync }
    assert_equal ['https://github.com/sponsors/listed'], project.reload.funding_links
    assert_nil FundingSource.instance_variable_get(:@github_sponsors_logins)
  ensure
    FundingSource.instance_variable_set(:@github_sponsors_logins, nil)
  end

  test 'set funding links ignores non-url values from unknown funding.yml keys' do
    project = create(:project, repository: { 'metadata' => { 'funding' => {
      'github' => nil,
      'open_collective' => 'hiddify',
      'custom' => ['https://github.com/hiddify/hiddify-manager/wiki/Support', 42],
      'bitcoin' => '3Epy7jyUUCVb1w12MNTu2JFVVhmfpr4EGX',
      'ethereum' => 1377979888499107190715896424743981346969345115104,
      'other' => 'https://example.com/donate'
    } } })

    project.set_funding_links

    assert_equal ['https://opencollective.com/hiddify', 'https://example.com/donate'], project.reload.funding_links
  end

  test 'reading funding links makes no http requests' do
    project = create(:project, repository: { 'metadata' => { 'funding' => { 'github' => 'someone' } } }, funding_links: ['https://github.com/sponsors/someone'])

    assert_equal ['https://github.com/sponsors/someone'], Project.find(project.id).funding_links
    assert_equal 'github.com', project.preferred_funding_platform
  end

  test 'total funded uses a database aggregate' do
    project = create(:project)
    fund = create(:fund)
    allocation = create(:allocation, fund: fund)
    create(:project_allocation, project: project, fund: fund, allocation: allocation, amount_cents: 100, paid_at: Time.current)
    create(:project_allocation, project: project, fund: fund, allocation: allocation, amount_cents: 250, paid_at: Time.current)
    create(:project_allocation, project: project, fund: fund, allocation: allocation, amount_cents: 9000)

    queries = record_select_queries do
      assert_equal 350, project.total_funded
    end

    assert_equal 1, queries.length
    assert_includes queries.first, 'SUM("project_allocations"."amount_cents")'
  end

  test 'stored preferred funding link and platform come from the stored funding source' do
    funding_source = create(:funding_source, url: 'https://patreon.com/stored', platform: 'patreon.com')
    project = create(
      :project,
      funding_links: ['https://opencollective.com/readme-funded'],
      funding_source: funding_source
    )

    assert_equal 'https://patreon.com/stored', project.stored_preferred_funding_link
    assert_equal 'patreon.com', project.stored_preferred_funding_platform
  end

  test 'stored preferred funding link and platform fall back to funding links without a stored source' do
    project = create(
      :project,
      funding_links: ['https://opencollective.com/readme-funded', 'https://patreon.com/readme-funded']
    )

    assert_equal 'https://opencollective.com/readme-funded', project.stored_preferred_funding_link
    assert_equal 'opencollective.com', project.stored_preferred_funding_platform
  end

  test 'an approved platform is preferred over an earlier unapproved one' do
    project = create(:project, funding_links: ['https://polar.sh/example', 'https://liberapay.com/example'])

    assert_equal 'liberapay.com', project.preferred_funding_platform
    assert_equal 'https://liberapay.com/example', project.link_for_preferred_platform
  end

  test 'stored preferred funding link is nil and platform unknown without any funding' do
    project = create(:project)

    assert_nil project.stored_preferred_funding_link
    assert_equal 'Unknown', project.stored_preferred_funding_platform
  end

  test 'open collective match returns the stored open collective url' do
    funding_source = create(:funding_source, url: 'https://opencollective.com/matched', platform: 'opencollective.com')
    project = create(:project, funding_source: funding_source)

    assert_equal 'https://opencollective.com/matched', project.open_collective_match
  end

  test 'open collective match is nil for a non open collective funding source' do
    funding_source = create(:funding_source, url: 'https://patreon.com/stored', platform: 'patreon.com')
    project = create(:project, funding_source: funding_source)

    assert_nil project.open_collective_match
  end

  test 'open collective match is nil without a funding source' do
    project = create(:project, funding_links: ['https://opencollective.com/readme-funded'])

    assert_nil project.open_collective_match
  end

  test 'open collective alternative returns the stored match for a github sponsors only project' do
    funding_source = create(:funding_source, url: 'https://opencollective.com/mapped-oc', platform: 'opencollective.com')
    project = create(
      :project,
      funding_links: ['https://github.com/sponsors/mappeduser'],
      funding_source: funding_source
    )

    assert_equal 'https://opencollective.com/mapped-oc', project.open_collective_alternative
  end

  test 'open collective alternative is nil without a github sponsors link' do
    funding_source = create(:funding_source, url: 'https://opencollective.com/matched', platform: 'opencollective.com')
    project = create(:project, funding_source: funding_source)

    assert_nil project.open_collective_alternative
  end

  test 'open collective alternative is nil when the match is already in funding links' do
    funding_source = create(:funding_source, url: 'https://opencollective.com/mapped-oc', platform: 'opencollective.com')
    project = create(
      :project,
      funding_links: ['https://github.com/sponsors/mappeduser', 'https://opencollective.com/mapped-oc'],
      funding_source: funding_source
    )

    assert_includes project.funding_links, 'https://opencollective.com/mapped-oc'
    assert_nil project.open_collective_alternative
  end
end
