require 'test_helper'
require 'sidekiq/api'
require 'sidekiq/job_retry'

class RegisterFundWebhookWorkerTest < ActiveSupport::TestCase
  test 'fund sync finishes and Sidekiq retries a throttled registration after the validation window' do
    fund = create(:fund, opencollective_project_id: 'project')
    stub_request(:post, %r{/api/graphql/v2}).with { |req| req.body.include?('project(slug:') }
      .to_return(body: { data: { project: { id: 'project' } } }.to_json)
    ledger = stub_request(:post, %r{/api/graphql/v2}).with { |req| req.body.include?('transactions(') }
      .to_return(body: { data: { transactions: { offset: 0, totalCount: 0, nodes: [] } } }.to_json)
    error = { message: 'Validation error: Too many webhook URL validations. Please wait before trying again.',
              extensions: { code: 'INTERNAL_SERVER_ERROR' } }
    registration = stub_request(:post, %r{/api/graphql/v2}).with { |req| req.body.include?('createWebhook(') }
      .to_return({ body: { errors: [error], data: { registration: nil } }.to_json },
                 { body: { data: { registration: { id: 'hook' } } }.to_json })

    RegisterFundWebhookWorker.clear
    SyncFundProjectWorker.new.perform(fund.id)
    assert fund.reload.last_synced_at
    job = RegisterFundWebhookWorker.jobs.find { |item| item['args'] == [fund.id] }
    assert job
    worker = RegisterFundWebhookWorker.new
    handler = Sidekiq::JobRetry.new(Sidekiq.default_configuration)
    started = Time.current
    assert_raises(Sidekiq::JobRetry::Handled) do
      handler.local(worker, job.to_json, job.fetch('queue')) { RegisterFundWebhookWorker.perform_one }
    end
    assert_nil fund.reload.oc_webhook_id
    scheduled = Sidekiq::RetrySet.new.find_job(job.fetch('jid'))
    assert scheduled
    assert_equal 'Fund::WebhookRateLimited', scheduled['error_class']
    assert_operator scheduled.at, :>=, started + 61.minutes
    assert_operator scheduled.at, :<=, Time.current + 61.minutes + 10.seconds

    assert_nil RegisterFundWebhookWorker.perform_async(fund.id)
    scheduled.add_to_queue
    RegisterFundWebhookWorker.perform_one
    assert_equal 'hook', fund.reload.oc_webhook_id
    worker.perform(fund.id)
    assert_requested registration, times: 2
    assert_requested ledger, times: 1
  ensure
    scheduled&.delete
    RegisterFundWebhookWorker.clear
  end

  test 'HTTP throttling honors numeric and HTTP-date Retry-After even with a non-JSON body' do
    fund = create(:fund, opencollective_project_id: 'project')
    freeze_time do
      ['120', 2.minutes.from_now.httpdate].each do |header|
        stub_request(:post, %r{/api/graphql/v2}).to_return(status: 429, headers: { 'Retry-After' => header }, body: 'Too Many Requests')
        error = assert_raises(Fund::WebhookRateLimited) { RegisterFundWebhookWorker.new.perform(fund.id) }
        assert_equal 120, error.retry_after
      end
    end
  end

  test 'an unreadable registration response keeps callback credentials out of the job error' do
    fund = create(:fund, opencollective_project_id: 'project')
    stub_request(:post, %r{/api/graphql/v2}).to_return(body: fund.webhook_url)
    error = assert_raises(RuntimeError) { RegisterFundWebhookWorker.new.perform(fund.id) }
    assert_includes error.message, 'JSON::ParserError'
    refute_includes error.message, fund.webhook_url
    assert_nil error.cause
  end

  test 'an unrelated GraphQL error goes to the dead set without retrying the create' do
    fund = create(:fund, opencollective_project_id: 'project')
    stub_request(:post, %r{/api/graphql/v2}).to_return(body: { errors: [{ message: 'Permission denied' }] }.to_json)
    worker = RegisterFundWebhookWorker.new
    error = assert_raises(RuntimeError) { worker.perform(fund.id) }
    assert_includes error.message, "fund #{fund.id}"
    assert_equal :kill, worker.sidekiq_retry_in_block.call(0, error)
    assert_nil fund.reload.oc_webhook_id
  end
end
