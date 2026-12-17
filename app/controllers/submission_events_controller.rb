# frozen_string_literal: true

class SubmissionEventsController < ApplicationController
  SUBMISSION_EVENT_ICONS = {
    'view_form' => 'eye',
    'start_form' => 'player_play',
    'complete_form' => 'check',
    'send_email' => 'mail_forward',
    'click_email' => 'hand_click',
    'api_complete_form' => 'check',
    'send_reminder_email' => 'mail_forward',
    'send_2fa_sms' => '2fa',
    'send_2fa_email' => '2fa',
    'send_sms' => 'send',
    'phone_verified' => 'phone_check',
    'email_verified' => 'email_check',
    'click_sms' => 'hand_click',
    'decline_form' => 'x',
    'delegate_form' => 'user_share',
    'start_verification' => 'player_play',
    'complete_verification' => 'check',
    'invite_party' => 'user_plus'
  }.freeze

  load_and_authorize_resource :submission

  def index
    if @submission.account.external_id? && @submission.completed_at?
      # One message may cover multiple recipients. Never expose BCCs or other notification addresses.
      @copy_recipients = EmailEvent.where(account_id: @submission.account_id, emailable: @submission.submitters,
                                          email: @submission.submitters.select(:email),
                                          tag: 'submitter_documents_copy', event_type: 'send').distinct.pluck(:email)
    end

    render :index, layout: 'plain'
  end
end
