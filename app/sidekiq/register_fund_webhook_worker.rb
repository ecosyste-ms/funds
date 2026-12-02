class RegisterFundWebhookWorker
  include Sidekiq::Job

  sidekiq_options queue: :funds, lock: :until_executed, lock_ttl: 12.hours.to_i
  sidekiq_retry_in do |_count, error|
    error.is_a?(Fund::WebhookRateLimited) ? error.retry_after : :kill
  end

  def perform(fund_id)
    fund = Fund.find_by(id: fund_id)
    fund&.with_lock { fund.setup_webhook }
  rescue JSON::ParserError, Faraday::Error => error
    raise "Open Collective webhook registration unconfirmed for fund #{fund_id} (#{error.class})", cause: nil
  end
end
