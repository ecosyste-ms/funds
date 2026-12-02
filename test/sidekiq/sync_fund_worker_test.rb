require 'test_helper'

class SyncFundWorkerTest < ActiveSupport::TestCase
  setup do
    @project = create(:project)
    @repository = { 'topics' => ['parsing'], 'tags' => ['v1'] }
    @package = { 'id' => 1, 'name' => 'parser', 'registry_url' => 'https://rubygems.org/gems/parser',
                 'repository_url' => @project.url, 'keywords' => ['ruby'] }
    @incoming = @package.merge('repo_metadata' => @repository)
  end

  test 'topic import keeps repository topics and stores the package once' do
    fund = create(:fund, primary_topic: 'parsing')
    endpoint = 'https://packages.ecosyste.ms/api/v1/keywords/parsing'
    stub_request(:get, endpoint).with(query: { page: 1, per_page: 100 })
      .to_return(body: { packages: [@incoming, @incoming] }.to_json)
    stub_request(:get, endpoint).with(query: { page: 2, per_page: 100 })
      .to_return(body: { packages: [] }.to_json)

    SyncFundWorker.new.perform(fund.id)

    assert_equal [@package], @project.reload.packages
    assert_equal @repository, @project.repository
    assert_equal %w[parsing ruby], @project.keywords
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
    assert_equal @repository, @project.repository
    assert_equal ['rubygems.org'], @project.registry_names
  end
end
