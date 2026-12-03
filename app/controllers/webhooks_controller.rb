class WebhooksController < ActionController::API

  EXPENSE_STATUS_EVENTS = %w[
    collective.expense.updated
    collective.expense.approved
    collective.expense.unapproved
    collective.expense.rejected
    collective.expense.deleted
    collective.expense.paid
    collective.expense.unpaid
    collective.expense.processing
    collective.expense.scheduledForPayment
    collective.expense.reApprovalRequested
    collective.expense.error
    collective.expense.invite.declined
  ].freeze

  def receive
    token = request.query_parameters['token']
    fund = Fund.find_signed(token, purpose: :opencollective_webhook) if token.is_a?(String)
    return head :unauthorized unless fund

    case params[:type]
    when 'collective.edited', 'collective.member.created'
      collective_id = params[:CollectiveId]
      if collective_id.present? && fund.opencollective_project&.dig('legacyId').to_s == collective_id.to_s
        fund.sync_opencollective_project_async
      end
    when *EXPENSE_STATUS_EVENTS
      expense_id = params.dig(:data, :expense, :id)
      if expense_id.present?
        Invitation.joins(:project_allocation).where(project_allocations: { fund_id: fund.id })
          .find_by(member_invitation_id: expense_id)&.sync_async
      end
    end

    render json: {status: 'ok'}
  end
end
