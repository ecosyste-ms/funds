class SyncInviteWorker
  include Sidekiq::Worker
  include Sidekiq::Status::Worker

  sidekiq_options queue: :invites, lock: :until_executing, lock_ttl: 12.hours.to_i

  def perform(invitation_id)
    Invitation.find_by_id(invitation_id).try(:sync)
  end
end
