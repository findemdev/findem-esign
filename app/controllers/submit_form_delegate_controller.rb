# frozen_string_literal: true

class SubmitFormDelegateController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  before_action :load_submitter

  def create
    return redirect_to submit_form_path(@submitter.slug) unless can_delegate?

    email = Submissions.normalize_email(params[:email])

    unless email&.match?(User::FULL_EMAIL_REGEXP) && !email.casecmp?(@submitter.email.to_s)
      return redirect_to submit_form_path(@submitter.slug), alert: 'Enter a different, valid email address.'
    end

    old_slug = @submitter.slug

    @submitter.with_lock do
      raise ActiveRecord::RecordNotFound if old_slug != @submitter.slug || !can_delegate?

      @submitter.submitter_versions.create!(slug: old_slug, email: @submitter.email,
                                            name: @submitter.name, phone: @submitter.phone)

      SubmissionEvents.create_with_tracking_data(@submitter, 'delegate_form', request,
                                                 { old_email: @submitter.email, email: })

      @submitter.values = Submitters.fetch_values_for_delegate(@submitter)
      Submitters.reset_marked_fields_for_delegate!(@submitter)

      @submitter.update!(email:, phone: nil, name: nil, sent_at: nil, opened_at: nil, slug: SecureRandom.base58(14))
    end

    SendSubmitterInvitationEmailJob.perform_async('submitter_id' => @submitter.id)

    WebhookUrls.enqueue_events(@submitter, 'form.delegated')

    redirect_to submit_form_delegated_path(old_slug)
  end

  private

  def can_delegate?
    submission = @submitter.submission
    return false if @submitter.declined_at? || @submitter.completed_at? || @submitter.viewer?
    return false if submission.completed_at? || submission.archived_at? || submission.expired?
    return false if submission.template&.archived_at?

    SigningSettings.delegatable?(@submitter) &&
      Submitters::AuthorizedForForm.call(@submitter, current_user, request, with_order: true) &&
      @submitter.account.account_configs.exists?(key: AccountConfig::ALLOW_TO_DELEGATE_KEY, value: true)
  end

  def load_submitter
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
  end
end
