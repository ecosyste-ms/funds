require 'test_helper'
require 'rake'

class TransactionImportTest < ActionDispatch::IntegrationTest
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:sync_transactions')
    @fund = create(:fund, opencollective_project_id: 'oc-fund', balance: 75)
    @first = transaction_node
    @second = transaction_node
  end

  def transaction_node
    { uuid: SecureRandom.uuid, amount: { value: 25, currency: 'USD' }, netAmount: { value: 25 },
      updatedAt: Time.current.iso8601, createdAt: 1.day.ago.iso8601, type: 'CREDIT', kind: 'CONTRIBUTION', fromAccount: { slug: 'sponsor' } }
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

  test 'imports transactions using the actual page length and verifies the returned versions' do
    request = sync_pages([@second])
    assert_requested request, times: 4
    assert_equal [@first[:uuid], @second[:uuid]].sort, @fund.transactions.pluck(:uuid).sort
    assert_equal 50, @fund.reload.balance
  end

  test 'an early empty page rolls back earlier rows and preserves the balance' do
    assert_match(/Incomplete OC transaction import/, assert_raises(Fund::TransactionImport::Error) { sync_pages([]) }.message)
    assert_empty @fund.transactions
    assert_equal 75, @fund.reload.balance
  end

  test 'a repeated UUID cannot satisfy the advertised transaction count' do
    assert_match(/repeated transaction UUID/, assert_raises(Fund::TransactionImport::Error) { sync_pages([@first]) }.message)
    assert_empty @fund.transactions
  end
  def page(nodes, total: nodes.size, offset: 0)
    { body: { data: { transactions: { nodes: nodes, totalCount: total, offset: offset } } }.to_json }
  end

  def run_import
    Rake::Task['funds:sync_transactions'].execute
  end

  test 'an upstream replacement holds the previous ledger and balance for reconciliation' do
    stub_request(:post, /graphql\/v2/).to_return(page([@first]), page([@second]))
    run_import
    error = assert_raises(Fund::TransactionImport::Error) { run_import }
    assert_includes error.message, @first[:uuid]
    assert_equal [@first[:uuid]], @fund.transactions.pluck(:uuid)
    assert_equal 25, @fund.reload.balance
  end

  test 'a conflict rolls back new rows, keeps both funds intact, and allows later funds to sync' do
    other = create(:fund, opencollective_project_id: 'oc-b', balance: 40)
    create(:transaction, fund: other, uuid: @first[:uuid], amount: 40, net_amount: 40)
    stub_request(:post, /graphql\/v2/).to_return do |req|
      account = JSON.parse(req.body).dig('variables', 'account', 'slug')
      account == @fund.oc_project_slug ? page([@second, @first]) : page([@first])
    end
    error = assert_raises(Fund::TransactionImport::Error) { run_import }
    assert_includes error.message, @first[:uuid]
    assert_empty @fund.transactions
    assert_equal 75, @fund.reload.balance
    assert_equal [@first[:uuid]], other.transactions.pluck(:uuid)
    assert_equal 25, other.reload.balance
  end

  test 'a same-count replacement during pagination restarts from the first page' do
    offsets = []
    stable = transaction_node
    responses = [page([@first], total: 2), page([@second], total: 2, offset: 1),
      page([stable], total: 2), page([@second], total: 2, offset: 1), page([stable, @second])]
    stub_request(:post, /graphql\/v2/).to_return do |req|
      offsets << JSON.parse(req.body).dig('variables', 'offset')
      responses.shift
    end
    run_import
    assert_equal [0, 1, 0, 1, 0], offsets
    assert_equal [stable[:uuid], @second[:uuid]].sort, @fund.transactions.pluck(:uuid).sort
    assert_equal 50, @fund.reload.balance
  end

  test 'a donor returning during an active import sees pending confirmation without fetching pages' do
    config = Fund.connection_pool.db_config.configuration_hash
    other = PG.connect(dbname: config.fetch(:database), host: config[:host], port: config[:port],
      user: config[:username], password: config[:password])
    other.exec_params('SELECT pg_advisory_lock(hashtextextended($1, 0))', ["funds.ledger.#{@fund.id}"])
    request = stub_request(:post, /graphql\/v2/)
    get donate_fund_path(@fund, OrderId: 123)
    assert_response :success
    assert_select 'h2', 'Donation confirmation pending'
    assert_not_requested request
  ensure
    other&.close
  end

  test 'remote reads finish before the fund row is locked' do
    events = []
    subscriber = ->(*args) { events << :lock if args.last[:sql].match?(/FROM "funds".*FOR UPDATE/) }
    stub_request(:post, /graphql\/v2/).to_return do |_req|
      events << :fetch
      page([@first])
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { run_import }
    assert_equal [:fetch, :lock], events
  end

  test 'a missing amount rolls back and records a fund-specific failure' do
    stub_request(:post, /graphql\/v2/).to_return(page([@first.merge(netAmount: { value: nil })]))
    error = assert_raises(Fund::TransactionImport::Error) { run_import }
    assert_includes error.message, @fund.slug
    assert_empty @fund.transactions
    assert_equal 75, @fund.reload.balance
  end

  test 'a donor sees pending confirmation until their order appears in this fund' do
    other = create(:fund)
    create(:transaction, fund: other, amount: 99, order: { legacyId: 123 })
    request = stub_request(:post, /graphql\/v2/).to_return({ status: 503, body: 'unavailable' },
      page([]), page([@first.merge(order: { legacyId: 123 })]))
    2.times do
      get donate_fund_path(@fund, OrderId: 123)
      assert_response :success
      assert_select 'h2', 'Donation confirmation pending'
    end
    get donate_fund_path(@fund, OrderId: 123)
    assert_response :success
    assert_select 'h2', 'Thank you'
    assert_includes response.body, '$25.00'
    assert_requested request, times: 3
  end

end
