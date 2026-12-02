class SyncFundProjectWorker
  include Sidekiq::Worker
  include Sidekiq::Status::Worker

  sidekiq_options queue: :funds, lock: :until_executing, lock_ttl: 12.hours.to_i

  def perform(fund_id)
    Fund.find_by_id(fund_id).try(:sync_opencollective_project)
  end
end
