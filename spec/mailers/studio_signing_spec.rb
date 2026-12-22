# frozen_string_literal: true

describe 'Studio signing email', type: :mailer do
  let(:account) { create(:account, name: 'Northwind', external_id: 'northwind') }
  let(:author) { create(:user, account:, first_name: 'Alex', last_name: 'Chen') }
  let(:template) do
    create(:template, account:, author:, name: 'Service agreement', only_field_types: %w[signature],
                      preferences: { 'documents_copy_email_attach_documents' => false,
                                     'completed_notification_email_attach_documents' => false })
  end
  let(:submission) { create(:submission, :with_submitters, template:, created_by_user: author, source: :invite) }
  let(:person) { submission.submitters.first }

  def render_message(message)
    mail = HtmlToPlainTextInterceptor.process(message.message)
    [Nokogiri::HTML(mail.html_part.decoded), mail.text_part.decoded]
  end

  before { create(:account_config, account:, key: SigningSettings::DELEGATE, value: true) }

  it 'identifies the sender, preserves the tracked private link in both parts and explains delegation' do
    html, text = render_message(SubmitterMailer.invitation_email(person))
    expect(html.at_css('h1').text).to eq(template.name)
    expect(html.text).to include('Signature requested', 'Alex Chen', 'Delegate')
    url = html.at_css('a')['href']
    expect(url).to include(person.slug, 't=')
    expect(text).to include(url, 'Delegate')
  end

  it 'offers delegation on an integration request only when it asks, and never when disabled' do
    submission.update!(source: :api)
    expect(render_message(SubmitterMailer.invitation_email(person)).last).not_to include('Delegate')
    person.update!(preferences: person.preferences.merge('allow_to_delegate' => true))
    expect(render_message(SubmitterMailer.invitation_email(person)).last).to include('Delegate')
    SigningSettings.new(account).save_rules!(order: false, delegate: false, reminders: false, first: nil, second: nil)
    expect(render_message(SubmitterMailer.invitation_email(person)).last).not_to include('Delegate')
    submission.update!(source: :invite)
    SigningSettings.new(account).remove(SigningSettings::DELEGATE)
    expect(render_message(SubmitterMailer.invitation_email(person)).last).not_to include('Delegate')
  end

  it 'gives CC recipients only a view action' do
    html, text = render_message(SubmitterMailer.invitation_view_email(person))
    expect(html.text).to include('View only', 'No signature is needed')
    expect(text).to include(person.slug)
    expect(text).not_to include('Delegate')
  end

  it 'keeps custom invitation text and subject without adding a second invitation' do
    template.update!(preferences: { 'request_email_body' => 'Please check item seven.',
                                    'request_email_subject' => 'Personal request' })
    message = SubmitterMailer.invitation_email(person)
    html, = render_message(message)
    expect(message.subject).to eq('Personal request')
    expect(html.text).to include('Please check item seven.')
    expect(html.css('a').pluck('href').count { |href| href.include?(person.slug) }).to eq(1)
  end

  it 'keeps the completed PDF and inline logo alongside both message formats' do
    Accounts.create_initial_configs(account)
    png = Rails.root.join('spec/fixtures/sample-image.png').binread
    create(:account_config, account:, key: SigningSettings::LOGO, value: Base64.strict_encode64(png))
    template.update!(preferences: {})
    person.update!(completed_at: Time.current)
    submission.update!(completed_at: Time.current)
    mail = HtmlToPlainTextInterceptor.process(SubmitterMailer.documents_copy_email(person).message)
    expect(mail.attachments['logo.png']).to be_inline
    expect(mail.attachments.any? { |part| part.decoded.start_with?('%PDF') }).to be(true)
    expect(mail.html_part.decoded).to include('View completed copy', 'cid:')
    expect(mail.text_part.decoded).to include(submission.slug)
  end

  it 'uses a signed preview for the copy and a workspace link for the sender without promising attachments' do
    person.update!(completed_at: Time.current, name: 'Jamie Lee')
    submission.update!(completed_at: Time.current)
    copy, text = render_message(SubmitterMailer.documents_copy_email(person, sig: true))
    expect(copy.at_css('a')['href']).to include(submission.slug, 'sig=')
    expect(text).to include('View completed copy', submission.slug)
    expect(text).not_to include('attachments')
    sender, = render_message(SubmitterMailer.completed_email(person, author))
    expect(sender.at_css('a')['href']).to end_with("/submissions/#{submission.id}")
    expect(sender.text).to include('Jamie Lee')
  end
end
