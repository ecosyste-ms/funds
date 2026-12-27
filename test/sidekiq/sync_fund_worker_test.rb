require 'test_helper'

class SyncFundWorkerTest < ActiveSupport::TestCase
  setup do
    @project = create(:project)
    @repository = { 'topics' => ['parsing'], 'tags' => ['v1'] }
    @package = { 'id' => 1, 'name' => 'parser', 'registry_url' => 'https://rubygems.org/gems/parser',
                 'repository_url' => @project.url, 'keywords_array' => ['ruby'] }
    @incoming = @package.merge('repo_metadata' => @repository)
  end

  test 'topic import keeps repository topics and stores the package once' do
    fund = create(:fund, primary_topic: 'parsing')
    endpoint = 'https://packages.ecosyste.ms/api/v1/keywords/parsing'
    stub_request(:get, endpoint).with(query: { page: 1, per_page: 100 })
      .to_return(body: { packages: [@incoming, @incoming] }.to_json)
    stub_request(:get, endpoint).with(query: { page: 2, per_page: 100 })
      .to_return(body: { packages: [] }.to_json)
    stub_request(:get, %r{repos.ecosyste.ms/api/v1/topics/parsing}).to_return(status: 503)

    SyncFundWorker.new.perform(fund.id)

    assert_equal [@package], @project.reload.packages
    assert_equal({ 'topics' => ['parsing'] }, @project.repository)
    assert_equal %w[parsing ruby], @project.keywords
  end

  test 'Redis topic discovery queues new repositories once across aliases and repeated syncs' do
    fund = create(:fund, primary_topic: 'redis', secondary_topics: %w[redis-db redisdb])
    redis = { html_url: 'https://github.com/redis/redis', topics: %w[cache redis redis-db] }
    client = { html_url: 'https://github.com/redis/redis-rb', topics: %w[redisdb ruby] }
    existing = { html_url: @project.url.upcase, topics: ['redis'] }
    stub_request(:get, %r{packages.ecosyste.ms/api/v1/keywords/}).to_return(body: { packages: [] }.to_json)
    { 'redis' => [redis, existing], 'redis-db' => [redis], 'redisdb' => [client] }.each do |topic, repos|
      stub_request(:get, "https://repos.ecosyste.ms/api/v1/topics/#{topic}")
        .with(query: { per_page: 100, sort: 'stargazers_count', fork: 'false', archived: 'false' })
        .to_return(body: { repositories: repos }.to_json)
    end

    SyncProjectWorker.clear
    assert_difference 'Project.count', 2 do
      2.times { SyncFundWorker.new.perform(fund.id) }
    end

    project = Project.find_by!(url: redis[:html_url])
    assert_equal redis[:topics], project.keywords
    assert_includes project.repos_api_url, '/repositories/lookup'
    assert_equal [[project.id], [Project.find_by!(url: client[:html_url]).id]], SyncProjectWorker.jobs.map { |job| job['args'] }
  ensure
    SyncProjectWorker.clear
  end

  test 'registry import keeps the repository separate from the stored package' do
    fund = create(:fund, registry_name: 'rubygems.org')
    endpoint = 'https://packages.ecosyste.ms/api/v1/registries/rubygems.org/packages'
    stub_request(:get, endpoint).with(query: { critical: 'true', page: 1, per_page: 100 })
      .to_return(body: [@incoming].to_json)
    stub_request(:get, endpoint).with(query: { critical: 'true', page: 2, per_page: 100 })
      .to_return(body: [].to_json)

    SyncFundWorker.new.perform(fund.id)

    assert_equal [@package], @project.reload.packages
    assert_equal({ 'topics' => ['parsing'] }, @project.repository)
    assert_equal ['rubygems.org'], @project.registry_names
  end
end
