# frozen_string_literal: true

describe 'Studio signing settings' do
  let(:account) { create(:account, external_id: 'northwind') }
  let(:other) { create(:account, external_id: 'another') }
  let(:admin) { create(:user, account:, platform_subject: 'alex') }
  let(:workspace) { account.uuid }
  let(:settings) { SigningSettings.new(account) }
  let(:template) { create(:template, account:, author: admin, submitter_count: 2, only_field_types: %w[text]) }
  let(:submission) { create(:submission, :with_submitters, template:, source: :invite, created_by_user: admin) }
  let(:first) { submission.submitters.find_by!(uuid: template.submitters.first['uuid']) }
  let(:second) { submission.submitters.find_by!(uuid: template.submitters.last['uuid']) }

  before do
    Accounts.create_initial_configs(account)
    sign_in admin
  end

  def update_rules(**attrs)
    patch settings_signing_path, params: { workspace:, **attrs }
  end

  def disclosure(operation, **attrs)
    patch disclosure_settings_signing_path, params: { workspace:, operation:, **attrs }
  end

  it 'shows the scoped settings and production callback, and never enables a default' do
    get settings_signing_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('Set up a production app', 'Enforce signing order', 'Automatic email reminders',
                                     'Allow signers to delegate', 'Company logo', 'Electronic records disclosure',
                                     "https://#{Docuseal::HOST}/contracts/imports/callback")
    expect(Submitters.signing_consent(account)).to be_nil
    expect(settings.value(SigningSettings::REMINDERS)).to be_nil
    expect(response.headers['Cache-Control']).to include('no-store')
  end

  it 'rejects member access, stale workspace forms, and standalone administrators' do
    update_rules(workspace: other.uuid, delegate: '1')
    expect(response).to redirect_to(root_path)
    expect(settings.value(SigningSettings::DELEGATE)).to be_nil

    [create(:user, account:, role: User::MEMBER_ROLE, platform_subject: 'member'), create(:user)].each do |user|
      sign_out admin
      sign_in user
      get settings_signing_path
      expect(response).to redirect_to(root_path)
      update_rules(workspace: user.account.uuid, order: '1')
      expect(response).to redirect_to(root_path)
      sign_out user
    end
    expect(AccountConfig.exists?(key: SigningSettings::ORDER)).to be(false)
  end

  it 'numbers parallel signers together and skips view-only roles' do
    roles = %w[buyer observer seller lawyer].zip([2, 1, 0, 0]).map do |uuid, order|
      { 'uuid' => uuid, 'order' => order }
    end
    expect(SigningSettings.invitation_steps(roles, ['observer'])).to eq('buyer' => 2, 'seller' => 1, 'lawyer' => 1)
  end

  it 'shows only this document’s recipient handoffs, without exposing BCC or unrelated addresses' do
    submission.update!(completed_at: Time.current)
    unrelated = create(:submission, :with_submitters, template:, source: :invite, created_by_user: admin)
    addresses = [[first, first.email], [first, 'private@example.test'], [unrelated.submitters.first, second.email]]
    addresses.each do |record, email|
      EmailEvent.create!(emailable: record, tag: 'submitter_documents_copy', email:, event_type: 'send',
                         message_id: SecureRandom.uuid, event_datetime: Time.current)
    end
    get submission_events_path(submission)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('It can still bounce', "Completed copy sent to #{first.email}")
    expect(response.body).not_to include('private@example.test')
    expect(response.body).not_to include(second.email)
  end

  it 'allows a delegate only on the current turn and retires the original link' do
    update_rules(order: '1', delegate: '1')
    expect(response).to redirect_to(settings_signing_path(anchor: 'rules'))
    expect(SigningSettings.new(other).value(SigningSettings::DELEGATE)).to be_nil
    sign_out admin
    get submit_form_path(second.slug)
    expect(response.body).to include(I18n.t('awaiting_completion_by_the_other_party'))
    email = 'replacement@example.test'
    post submit_form_delegate_index_path(second.slug), params: { email: }
    expect(second.reload.email).not_to eq(email)
    get submit_form_path(first.slug)
    expect(response.body).to include('delegate_button')
    old = first.slug
    post submit_form_delegate_index_path(old), params: { email: first.email }
    expect(first.reload.slug).to eq(old)
    post submit_form_delegate_index_path(old), params: { email: }
    expect(first.reload.slug).not_to eq(old)
    expect(first.email).to eq(email)
    expect(first.submission_events.where(event_type: 'delegate_form').count).to eq(1)
    expect(SendSubmitterInvitationEmailJob.jobs.last['args']).to eq([{ 'submitter_id' => first.id }])
    get submit_form_path(old)
    expect(response).to redirect_to(submit_form_delegated_path(old))
  end

  it 'refreshes the Studio directory when an admin reaches the wizard from settings with an expired session' do
    allow(ContractArchive::Docusign).to receive(:enabled?).with(account).and_return(true)
    allow(ContractArchive::Directory).to receive(:for).and_return(nil)
    url = 'https://studio.example.test/sign?next=%2Fcontracts%2Fnew'
    allow(PlatformEntry).to receive(:url_for).and_call_original
    allow(PlatformEntry).to receive(:url_for).with(new_contract_path).and_return(url)
    get settings_signing_path
    expect(response.body).to include(url)
  end

  it 'sequences direct invitations even if the sender requests random order' do
    update_rules(order: '1')
    people = %w[first@example.test second@example.test].map { |email| { email: }.with_indifferent_access }
    requests = Submissions.create_from_submitters(
      template:, user: admin, source: :invite, submitters_order: 'random', submissions_attrs: [{ submitters: people }]
    )
    Submissions.send_signature_requests(requests)
    expect(requests.first).to be_submitters_order_preserved
    expect(requests.first.submitters.last.sent_at).to be_nil
    invited = SendSubmitterInvitationEmailJob.jobs.pluck('args')
    expect(invited).to eq([[{ 'submitter_id' => requests.first.submitters.first.id }]])
  end

  it 'keeps delegation out of app submissions that do not ask for it and checks consent on the current turn' do
    update_rules(order: '1', delegate: '1')
    disclosure('draft', version: 'v1', disclosure: 'Test disclosure')
    disclosure('publish', stamp: settings.disclosure_stamp, confirmed: '1')
    consent = Submitters.signing_consent(account)
    sign_out admin
    post submit_form_consent_index_path(second.slug), params: consent.slice('version', 'sha256')
    expect(response).to have_http_status(:unprocessable_content)
    expect(second.submission_events.where(event_type: 'accept_consent')).to be_empty
    submission.update!(source: 'api')
    get submit_form_path(first.slug)
    expect(response.body).not_to include('delegate_button')
    original = first.email
    post submit_form_delegate_index_path(first.slug), params: { email: 'changed@example.test' }
    expect(first.reload.email).to eq(original)
  end

  it 'rejects invalid schedules without applying other rules' do
    update_rules(order: '1', reminders: '1', first: '7', second: '3')
    expect(flash[:alert]).to include('increasing')
    expect(settings.value(SigningSettings::ORDER)).to be_nil
    expect(settings.value(SigningSettings::REMINDERS)).to be_nil
    update_rules(reminders: '1', first: '5', second: '')
    expect(settings.value(SigningSettings::REMINDERS)['days']).to eq([5])
  end

  it 'keeps drafts private, rejects stale and unconfirmed reviews and publishes exactly the reviewed version' do
    disclosure('draft', version: 'v1', disclosure: 'Original')
    stamp = settings.disclosure_stamp
    disclosure('draft', version: 'v2', disclosure: "Review <this>\r\ncarefully.")
    disclosure('publish', stamp:, confirmed: '1')
    expect(Submitters.signing_consent(account)).to be_nil
    disclosure('publish', stamp: settings.disclosure_stamp)
    expect(Submitters.signing_consent(account)).to be_nil
    get settings_signing_path
    expect(response.body).to include('Review &lt;this&gt;')
    disclosure('publish', stamp: settings.disclosure_stamp, confirmed: '1')
    expect(Submitters.signing_consent(account)).to include('version' => 'v2', 'text' => "Review <this>\ncarefully.")
    expect(Submitters.signing_consent(other)).to be_nil
    expect(settings.value(SigningSettings::DRAFT)).to be_nil
    get submit_form_path(first.slug)
    expect(response.body).to include('Review &lt;this&gt;')
    disclosure('draft', version: 'v2', disclosure: 'Replacement')
    expect(flash[:alert]).to include('new version')
    disclosure('disable', stamp: settings.disclosure_stamp, confirmed: '1')
    expect(Submitters.signing_consent(account)).to be_nil
  end

  it 'accepts only a real raster logo, re-encodes it and uses it in the signer page and email' do
    bad = Rack::Test::UploadedFile.new(StringIO.new('<svg/>'), 'image/png', true, original_filename: 'image.png')
    patch logo_settings_signing_path, params: { workspace:, logo: bad }
    expect(settings.value(SigningSettings::LOGO)).to be_nil
    file = Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/sample-image.png'), 'image/png')
    patch logo_settings_signing_path, params: { workspace:, logo: file }
    logo = settings.value(SigningSettings::LOGO)
    expect(logo).to be_present
    image = Vips::Image.pngload_buffer(Base64.strict_decode64(logo))
    expect(image.width).to be <= 360
    expect(image.height).to be <= 112
    expect(SigningSettings.new(other).value(SigningSettings::LOGO)).to be_nil
    get submit_form_path(first.slug)
    expect(response.body.include?(logo)).to be(true)
    expect(SubmitterMailer.invitation_email(first).attachments['logo.png']).to be_present
    patch logo_settings_signing_path, params: { workspace:, remove: '1' }
    expect(settings.value(SigningSettings::LOGO)).to be_nil
  end
end
