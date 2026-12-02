class SyncProjectWorker
  include Sidekiq::Worker
  include Sidekiq::Status::Worker

  sidekiq_options queue: :projects, lock: :until_executed, lock_ttl: 12.hours.to_i

  def perform(project_id)
    Project.find_by_id(project_id).try(:sync)
  end
end
