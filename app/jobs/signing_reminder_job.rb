# frozen_string_literal: true

# A reminder belongs to one successful invitation, recipient and schedule.
# Integrations manage their own notifications. Never put an email or a signing link in Redis.
class SigningReminderJob
  include Sidekiq::Job

  def self.schedule(invitation)
    signer = invitation.submitter
    return unless eligible?(signer)

    schedule = SigningSettings.new(signer.account).value(SigningSettings::REMINDERS)
    return unless schedule

    schedule.fetch('days').each do |day|
      perform_in(day.days, invitation.id, day, schedule.fetch('generation'), recipient(signer))
    end
  end

  def self.eligible?(signer)
    signer.account.external_id? && signer.submission.source.in?(%w[invite bulk]) &&
      !signer.viewer? && signer.email.present? && signer.preferences['send_email'] != false
  end

  def self.recipient(signer)
    Digest::SHA256.hexdigest([signer.slug, signer.email].to_json)
  end

  def perform(invitation_id, day, generation, recipient)
    invitation = SubmissionEvent.find_by(id: invitation_id, event_type: 'send_email')
    signer = invitation&.submitter
    return unless signer

    signer.with_lock do
      next unless self.class.eligible?(signer) && self.class.recipient(signer) == recipient
      next unless due?(invitation, day, generation) && pending?(signer)
      next if already_sent?(signer, invitation_id, day)

      deliver(signer)
      SubmissionEvent.create!(submitter: signer, event_type: 'send_reminder_email',
                              data: { invitation_id:, day: })
    end
  end

  private

  def due?(invitation, day, generation)
    signer = invitation.submitter
    schedule = SigningSettings.new(signer.account).value(SigningSettings::REMINDERS)
    return false unless schedule && schedule['generation'] == generation && schedule['days'].include?(day)

    due = invitation.created_at + day.days
    Time.current >= due && Time.current < due + 1.day &&
      !signer.submission_events.where(event_type: %w[send_email delegate_form bounce_email complaint_email])
             .exists?(id: (invitation.id + 1)..)
  end

  def already_sent?(signer, invitation_id, day)
    signer.submission_events.where(event_type: 'send_reminder_email').exists?(data: { invitation_id:, day: })
  end

  def pending?(signer)
    submission = signer.submission
    return false if signer.completed_at? || signer.declined_at? || submission.completed_at? || submission.archived_at?
    return false if submission.expired? || submission.template&.archived_at? || signer.account.archived_at?
    return false if submission.submitters.where.not(declined_at: nil).exists?

    Submitters::AuthorizedForForm.pass_signing_turn?(signer) &&
      Accounts.can_send_invitation_emails?(signer.account) && Accounts.can_send_emails?(signer.account, on_events: true)
  end

  def deliver(signer)
    mail = SubmitterMailer.invitation_email(signer)
    Submitters::ValidateSending.call(signer, mail)
    mail.subject = "Reminder — #{mail.subject}"
    mail.deliver_now!
  end
end
