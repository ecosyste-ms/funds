require 'test_helper'
require 'rake'

class TransactionImportTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:sync_transactions')
    @fund = create(:fund, opencollective_project_id: 'oc-fund', balance: 50)
    @first = transaction_node
    @second = transaction_node
  end

  def transaction_node
    { uuid: SecureRandom.uuid, amount: { value: 25, currency: 'USD' }, netAmount: { value: 25 },
      createdAt: 1.day.ago.iso8601, type: 'CREDIT', kind: 'CONTRIBUTION', fromAccount: { slug: 'sponsor' } }
  end

  def sync_pages(second_page)
    request = stub_request(:post, /graphql\/v2/).to_return do |req|
      offset = JSON.parse(req.body).dig('variables', 'offset')
      nodes = offset.zero? ? [@first] : second_page
      { body: { data: { transactions: { offset: offset, totalCount: 2, nodes: nodes } } }.to_json }
    end
    Rake::Task['funds:sync_transactions'].execute
    request
  end

  test 'imports distinct transactions once using the actual page length' do
    request = sync_pages([@second])
    assert_requested request, times: 2
    assert_equal [@first[:uuid], @second[:uuid]].sort, @fund.transactions.pluck(:uuid).sort
    assert_equal 50, @fund.reload.balance
  end

  test 'an early empty page rolls back earlier rows and preserves the balance' do
    assert_match(/Incomplete OC transaction import/, assert_raises(RuntimeError) { sync_pages([]) }.message)
    assert_empty @fund.transactions
    assert_equal 50, @fund.reload.balance
  end

  test 'a repeated UUID cannot satisfy the advertised transaction count' do
    assert_match(/repeated transaction UUID/, assert_raises(RuntimeError) { sync_pages([@first]) }.message)
    assert_empty @fund.transactions
  end
end
