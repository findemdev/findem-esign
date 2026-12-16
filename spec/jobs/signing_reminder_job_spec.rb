# frozen_string_literal: true

describe SigningReminderJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:account) { create(:account, external_id: 'studio') }
  let(:author) { create(:user, account:, platform_subject: 'sender') }
  let(:template) { create(:template, account:, author:, submitter_count: 2, only_field_types: %w[text]) }
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author, source: :invite) }
  let(:signer) { submission.submitters.find_by!(uuid: template.submitters.first['uuid']) }
  let(:settings) { SigningSettings.new(account) }

  before do
    allow(Accounts).to receive(:can_send_emails?).and_return(true)
    described_class.clear
    settings.save_rules!(order: false, delegate: false, reminders: true, first: '3', second: '7')
  end

  def invite(recipient = signer)
    SendSubmitterInvitationEmailJob.new.perform('submitter_id' => recipient.id)
    described_class.jobs.pluck('args')
  end

  def run(args)
    described_class.new.perform(*args)
  end

  it 'sends exactly one reminder per day from the latest invitation without resetting the invitation date' do
    original = invite.first
    first, second = invite.last(2)
    sent_at = signer.reload.sent_at
    expect([first[1], second[1]]).to eq([3, 7])
    expect(first.to_json.include?(signer.email)).to be(false)
    expect(first.to_json.include?(signer.slug)).to be(false)
    expect { run(first) }.not_to change(ActionMailer::Base.deliveries, :size)
    travel 3.days + 1.minute
    expect { run(original) }.not_to change(ActionMailer::Base.deliveries, :size)
    expect { 2.times { run(first) } }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(ActionMailer::Base.deliveries.last.subject).to start_with('Reminder')
    travel 4.days
    expect { run(second) }.to change(ActionMailer::Base.deliveries, :size).by(1)
    expect(signer.submission_events.where(event_type: 'send_reminder_email').count).to eq(2)
    expect(signer.reload.sent_at).to eq(sent_at)
  end

  it 'does not send after reassignment, completion, expiry, archival, decline, a change of turn or cancellation' do
    recipient = submission.submitters.find_by!(uuid: template.submitters.last['uuid'])
    original_email = recipient.email
    args = invite(recipient).first
    travel 3.days + 1.minute
    expect do
      recipient.update!(email: 'changed@example.test')
      run(args)
      recipient.update!(email: original_email, completed_at: Time.current)
      run(args)
      recipient.update!(completed_at: nil)
      submission.update!(expire_at: 1.hour.ago)
      run(args)
      submission.update!(expire_at: nil, archived_at: Time.current)
      run(args)
      submission.update!(archived_at: nil)
      signer.update!(declined_at: Time.current)
      run(args)
      signer.update!(declined_at: nil)
      settings.save_rules!(order: true, delegate: false, reminders: true, first: '3', second: '7')
      run(args)
      settings.save_rules!(order: false, delegate: false, reminders: false, first: nil, second: nil)
      settings.save_rules!(order: false, delegate: false, reminders: true, first: '3', second: '7')
      run(args)
    end.not_to change(ActionMailer::Base.deliveries, :size)
  end

  it 'does not schedule integration emails or disabled reminders' do
    submission.update!(source: 'api')
    expect(invite).to be_empty
    submission.update!(source: 'invite')
    settings.remove(SigningSettings::REMINDERS)
    expect(invite).to be_empty
  end
end
