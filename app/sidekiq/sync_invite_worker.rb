class SyncInviteWorker
  include Sidekiq::Worker
  include Sidekiq::Status::Worker

  sidekiq_options queue: :invites, lock: :until_executing, lock_ttl: 12.hours.to_i, retry: 5

  def perform(invitation_id)
    invitation = Invitation.find_by_id(invitation_id)
    return unless invitation

    event = invitation.sync
    raise Invitation::SyncError, "Could not sync invitation #{invitation_id}: #{event&.message}" unless event&.success?
  end
end
