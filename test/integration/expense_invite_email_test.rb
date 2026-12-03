require 'test_helper'
require 'rake'

class ExpenseInviteEmailTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('funds:send_expense_emails')
    @fund = create(:fund)
    @allocation = create(:allocation, fund: @fund, created_at: Time.zone.local(2026, 11, 1, 12))
    @project = create(:project, funding_rejected: false, owner: { 'login' => 'example', 'email' => 'maintainer@example.com' })
    @pa = create(:project_allocation, fund: @fund, allocation: @allocation, project: @project, funding_source: nil,
      amount_cents: 5000, created_at: Time.zone.local(2026, 11, 1, 12))
    stub_request(:post, /graphql\/v2/).with { |req| req.body.include?('draftExpenseAndInviteUser') }
      .to_return(body: { data: { draftExpenseAndInviteUser: { id: 'expense-id', legacyId: 285877, status: 'DRAFT', draftKey: 'draft-key' } } }.to_json)
  end

  test 'payout emails the draft link once with the month-end deadline' do
    travel_to Time.zone.local(2026, 11, 15, 12) do
      assert_emails(1) { @pa.payout }

      mail = ActionMailer::Base.deliveries.last
      assert_equal ['maintainer@example.com'], mail.to
      assert_includes mail.text_part.decoded, 'key=draft-key'
      assert_includes mail.text_part.decoded, 'November 28, 2026'
      invitation = @pa.reload.invitation
      assert_equal '2026-11-28', invitation.events.for_type('expense_email_sent').sole.metadata['deadline']

      assert_no_emails do
        @pa.payout
        Rake::Task['funds:send_expense_emails'].execute
      end
    end
  end

  test 'the maintainer can still decline after payout until the month-end close' do
    travel_to(Time.zone.local(2026, 11, 15, 12)) { @pa.payout }
    invitation = @pa.reload.invitation

    travel_to Time.zone.local(2026, 11, 20) do
      assert_not invitation.expired?
      invitation.reject!
      assert @project.reload.funding_rejected?
    end
    travel_to(Time.zone.local(2026, 11, 28, 11, 59)) { assert_not invitation.reload.expired? }
    travel_to(Time.zone.local(2026, 11, 28, 12, 1)) { assert invitation.reload.expired? }
  end

  test 'a failed send is recorded and retried by the daily task' do
    travel_to Time.zone.local(2026, 11, 15, 12) do
      ActionMailer::MessageDelivery.any_instance.stubs(:deliver_now).raises(Net::SMTPServerBusy, 'busy')
      @pa.payout
      ActionMailer::MessageDelivery.any_instance.unstub(:deliver_now)

      invitation = @pa.reload.invitation
      assert @pa.paid_at
      assert_equal 'Net::SMTPServerBusy: busy', invitation.events.errors.for_type('expense_email_failed').sole.message

      assert_emails(1) { Rake::Task['funds:send_expense_emails'].execute }
      assert invitation.events.successes.for_type('expense_email_sent').exists?
    end
  end

  test 'the daily task skips submitted, expired, deleted and rejected drafts' do
    travel_to(Time.zone.local(2026, 11, 15, 12)) { @pa.payout }
    ProjectAllocationEvent.where(event_type: 'expense_email_sent').delete_all
    invitation = @pa.reload.invitation

    travel_to Time.zone.local(2026, 11, 16) do
      invitation.update!(status: 'PENDING')
      assert_no_emails { Rake::Task['funds:send_expense_emails'].execute }
      invitation.update!(status: 'DRAFT', deleted_at: Time.current)
      assert_no_emails { Rake::Task['funds:send_expense_emails'].execute }
      invitation.update!(deleted_at: nil)
      @project.update!(funding_rejected: true)
      assert_no_emails { Rake::Task['funds:send_expense_emails'].execute }
      @project.update!(funding_rejected: false)
      assert_emails(1) { Rake::Task['funds:send_expense_emails'].execute }
    end
    ProjectAllocationEvent.where(event_type: 'expense_email_sent').delete_all
    travel_to(Time.zone.local(2026, 11, 28, 13)) { assert_no_emails { Rake::Task['funds:send_expense_emails'].execute } }
  end

  test 'a draft created after a held close is open until the following close' do
    travel_to(Time.zone.local(2026, 12, 15, 12)) do
      @pa.payout
      invitation = @pa.reload.invitation
      assert_equal Time.zone.local(2026, 12, 28, 12), invitation.decline_deadline
      assert_includes ActionMailer::Base.deliveries.last.text_part.decoded, 'December 28, 2026'
    end
  end

  test 'the daily task leaves vendor drafts, superseded drafts and rows without a snapshot alone' do
    travel_to Time.zone.local(2026, 11, 16) do
      vendor = create(:project_allocation, fund: @fund, allocation: @allocation, project: create(:project), amount_cents: 5000)
      create(:invitation, project_allocation: vendor, email: 'vendor@example.com', member_invitation_id: '1', status: 'DRAFT',
        data: { 'status' => 'DRAFT', 'draftKey' => 'vendor-key' })
      create(:invitation, project_allocation: vendor, email: 'nodata@example.com', member_invitation_id: '2', status: 'DRAFT', data: nil)
      @pa.payout
      ProjectAllocationEvent.where(event_type: 'expense_email_sent').delete_all
      create(:invitation, project_allocation: @pa, member_invitation_id: '3', status: 'APPROVED',
        data: { 'status' => 'APPROVED', 'aggregated_allocation_ids' => [@pa.id] })

      assert_no_emails { Rake::Task['funds:send_expense_emails'].execute }
    end
  end

  test 'a draft submitted before the send is not emailed' do
    travel_to Time.zone.local(2026, 11, 15, 12) do
      ActionMailer::MessageDelivery.any_instance.stubs(:deliver_now).raises(Net::SMTPServerBusy, 'busy')
      @pa.payout
      ActionMailer::MessageDelivery.any_instance.unstub(:deliver_now)
      invitation = @pa.reload.invitation
      invitation.update!(status: 'PENDING')

      assert_no_emails { invitation.send_expense_invite_email }
    end
  end
end
