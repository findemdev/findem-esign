# frozen_string_literal: true

describe 'Delegation of API submissions' do
  let(:account) { create(:account, external_id: 'northwind') }
  let(:author) { create(:user, account:) }
  let(:template) do
    create(:template, account:, author:, submitter_count: 2, only_field_types: %w[text signature image])
  end
  let(:replacement) { 'replacement@example.test' }
  let(:setting) { create(:account_config, account:, key: SigningSettings::DELEGATE, value: true) }
  let(:first_signer) { signer('First Party') }
  let(:second_signer) { signer('Second Party') }

  before do
    Accounts.create_initial_configs(account)
    setting
  end

  def signer(role)
    uuid = template.submitters.find { |s| s['name'] == role }['uuid']

    Submission.last.submitters.find_by!(uuid:)
  end

  def send_request(first: {}, second: {}, **attrs)
    post '/api/submissions', headers: { 'x-auth-token': author.access_token.token }, params: {
      template_id: template.id,
      submitters: [{ role: 'First Party', email: 'first@example.test', name: 'Pat First', **first },
                   { role: 'Second Party', email: 'second@example.test', **second }],
      **attrs
    }.to_json
  end

  def offered?(submitter)
    get submit_form_path(submitter.slug)
    expect(response).to have_http_status(:ok)

    on_page = response.body.include?('delegate_button')
    in_email = SubmitterMailer.invitation_email(submitter).body.decoded.include?('Should someone else sign?')
    expect(in_email).to be(on_page)

    on_page
  end

  def delegate(submitter, email: replacement)
    post submit_form_delegate_index_path(submitter.slug), params: { email: }

    submitter.reload.email == email
  end

  def field_uuid(role, type)
    uuid = template.submitters.find { |s| s['name'] == role }['uuid']

    template.fields.find { |f| f['submitter_uuid'] == uuid && f['type'] == type }['uuid']
  end

  describe 'who can delegate' do
    it 'lets only the signer the request names delegate' do
      send_request(second: { allow_to_delegate: true })
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.map { |s| s['preferences']['allow_to_delegate'] }).to eq([nil, true])

      expect(offered?(first_signer)).to be(false)
      expect(delegate(first_signer)).to be(false)

      old_slug = second_signer.slug
      expect(offered?(second_signer)).to be(true)
      expect(delegate(second_signer)).to be(true)
      expect(second_signer.slug).not_to eq(old_slug)
      expect(SendSubmitterInvitationEmailJob.jobs.last['args']).to eq([{ 'submitter_id' => second_signer.id }])

      get submit_form_path(old_slug)
      expect(response).to redirect_to(submit_form_delegated_path(old_slug))
    end

    it 'takes the option for one signer at a time, never for the whole request' do
      send_request(allow_to_delegate: true, second: { allow_to_delegate: false })
      expect(delegate(first_signer)).to be(false)
      expect(delegate(second_signer)).to be(false)

      post '/api/submissions', headers: { 'x-auth-token': author.access_token.token }, params: {
        template_id: template.id, emails: 'only@example.test', allow_to_delegate: true
      }.to_json
      expect(signer('First Party').email).to eq('only@example.test')
      expect(delegate(signer('First Party'))).to be(false)
    end

    it 'keeps every signer in place when the request does not ask' do
      send_request

      [first_signer, second_signer].each do |submitter|
        expect(offered?(submitter)).to be(false)
        expect(delegate(submitter)).to be(false)
      end
    end

    it 'answers 422 to an option that is not true or false' do
      expect { send_request(second: { allow_to_delegate: '' }) }.not_to change(Submission, :count)
      expect(response).to have_http_status(:unprocessable_content)
    end

    it 'does not carry the option to a submission from another source' do
      send_request(second: { allow_to_delegate: true })

      %w[embed link mcp].each do |source|
        Submission.last.update!(source:)

        expect(offered?(second_signer.reload)).to be(false)
        expect(delegate(second_signer)).to be(false)
      end
    end

    it 'leaves standalone accounts as they were' do
      account.update!(external_id: nil)
      send_request

      expect(delegate(second_signer)).to be(true)
    end

    [nil, false].each do |value|
      context "when the account setting is #{value.nil? ? 'missing' : 'off'}" do
        let(:setting) { create(:account_config, account:, key: SigningSettings::DELEGATE, value:) unless value.nil? }

        it 'ignores the option' do
          send_request(second: { allow_to_delegate: true })

          expect(offered?(second_signer)).to be(false)
          expect(delegate(second_signer)).to be(false)
        end
      end
    end

    it 'waits for the signer’s turn and their email code' do
      create(:account_config, account:, key: SigningSettings::ORDER, value: true)
      send_request(first: { allow_to_delegate: true, require_email_2fa: true }, second: { allow_to_delegate: true })

      expect(delegate(second_signer)).to be(false)
      expect(delegate(first_signer)).to be(false)
    end
  end

  describe 'what the next person sees' do
    let(:marked) { { preferences: { reset_on_delegate: true } } }
    let(:text) { field_uuid('Second Party', 'text') }

    def text_name(role)
      uuid = template.submitters.find { |s| s['name'] == role }['uuid']

      template.fields.find { |f| f['submitter_uuid'] == uuid && f['type'] == 'text' }['name']
    end

    # The form is given the field definitions as well as the values: neither may name the previous signer.
    def form_page(submitter)
      get submit_form_path(submitter.slug)

      response.body
    end

    it 'clears a value the sender marked as the signer’s own, and keeps the other signer’s' do
      send_request(first: { values: { text_name('First Party') => 'Pat First' },
                            fields: [{ name: text_name('First Party'), **marked }] },
                   second: { allow_to_delegate: true, values: { text_name('Second Party') => 'Sam Second' },
                             fields: [{ name: text_name('Second Party'), **marked }] })

      expect(second_signer.values[text]).to eq('Sam Second')
      expect(form_page(second_signer)).to include('Sam Second')

      expect(delegate(second_signer)).to be(true)
      expect(second_signer.values).not_to have_key(text)
      expect(second_signer.preferences['default_values']).not_to have_key(text)
      expect(form_page(second_signer)).not_to include('Sam Second')
      expect(first_signer.values.values).to include('Pat First')
    end

    it 'clears what the previous signer typed over it' do
      send_request(second: { allow_to_delegate: true, fields: [{ name: text_name('Second Party'), **marked }] })
      put submit_form_path(second_signer.slug), params: { values: { text => 'Typed Name' } }
      expect(second_signer.reload.values[text]).to eq('Typed Name')

      expect(delegate(second_signer)).to be(true)
      expect(form_page(second_signer)).not_to include('Typed Name')
    end

    it 'keeps an unmarked value and a marked value the signer cannot change' do
      [{}, { readonly: true, **marked }].each do |attrs|
        send_request(second: { allow_to_delegate: true, values: { text_name('Second Party') => '12 months' },
                               fields: [{ name: text_name('Second Party'), **attrs }] })

        current = signer('Second Party')
        expect(delegate(current)).to be(true)
        expect(current.values[text]).to eq('12 months')
        expect(form_page(current)).to include('12 months')
      end
    end

    it 'clears a value that was filled in before the sender marked the field' do
      send_request(second: { allow_to_delegate: true, values: { text_name('Second Party') => 'Sam Second' } })
      put "/api/submitters/#{second_signer.id}", headers: { 'x-auth-token': author.access_token.token }, params: {
        fields: [{ name: text_name('Second Party'), **marked }]
      }.to_json
      expect(response).to have_http_status(:ok)
      expect(form_page(second_signer)).to include('Sam Second')

      expect(delegate(second_signer)).to be(true)
      expect(form_page(second_signer)).not_to include('Sam Second')
    end

    it 'clears the default of a field the template marks, for this submission only' do
      template.fields.find { |f| f['uuid'] == text }
              .merge!('default_value' => 'Sam Second', **marked.deep_stringify_keys)
      template.save!
      send_request(second: { allow_to_delegate: true })
      expect(form_page(second_signer)).to include('Sam Second')

      expect(delegate(second_signer)).to be(true)
      expect(form_page(second_signer)).not_to include('Sam Second')
      expect(template.reload.fields.pluck('default_value')).to include('Sam Second')
    end

    it 'keeps the previous signer’s upload to a marked field off the next person’s page' do
      image = field_uuid('Second Party', 'image')
      send_request(second: { allow_to_delegate: true, fields: [{ uuid: image, **marked }] })
      file = Rack::Test::UploadedFile.new(Rails.root.join('spec/fixtures/sample-image.png'), 'image/png')
      upload = Submitters.create_attachment!(second_signer, file)
      second_signer.update!(values: { image => upload.uuid })
      expect(form_page(second_signer)).to include(upload.uuid)

      expect(delegate(second_signer)).to be(true)
      expect(form_page(second_signer)).not_to include(upload.uuid)
    end
  end

  describe 'what the API reports' do
    it 'names both people on the delegate_form event only' do
      send_request(second: { allow_to_delegate: true })
      create(:submission_event, submission: Submission.last, submitter: second_signer, event_type: 'email_verified',
                                data: { email: 'second@example.test' })
      delegate(second_signer)

      get "/api/submissions/#{Submission.last.id}", headers: { 'x-auth-token': author.access_token.token }

      events = response.parsed_body['submission_events'].to_h { |e| [e['event_type'], e['data']] }
      expect(events['delegate_form']).to eq('old_email' => 'second@example.test', 'email' => replacement)
      expect(events['email_verified']).to eq({})
    end

    it 'sends form.delegated once, to the webhooks that ask for it' do
      asked = create(:webhook_url, account:, events: ['form.delegated'])
      create(:webhook_url, account:)
      send_request(second: { allow_to_delegate: true })

      expect { delegate(first_signer) }.not_to change(SendFormDelegatedWebhookRequestJob.jobs, :size)
      expect { delegate(second_signer) }.to change(SendFormDelegatedWebhookRequestJob.jobs, :size).by(1)
      expect(SendFormDelegatedWebhookRequestJob.jobs.last['args'].first)
        .to include('submitter_id' => second_signer.id, 'webhook_url_id' => asked.id)
    end
  end
end
