# frozen_string_literal: true

require 'zip'

describe 'Signed contract import wizard' do
  let(:account) { create(:account, external_id: 'studio-a') }
  let(:admin) { create(:user, account:, platform_subject: 'importer', email: 'admin@example.test') }
  let(:directory) do
    ContractArchive::Directory.new([{ 'sub' => 'importer', 'email' => admin.email },
                                    { 'sub' => 'member', 'email' => 'member@example.test' }])
  end
  let(:pdf) { Rails.root.join('spec/fixtures/sample-document.pdf').binread }
  let(:api) { 'https://demo.docusign.net/restapi/v2.1/accounts/acme/envelopes' }
  let(:batch) { ContractImport.order(:id).last }
  let(:url) { "/contracts/imports/#{batch.id}" }

  before do
    Accounts.create_initial_configs(account)
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    reset!
    sign_in admin
  end

  def archive(count = nil)
    Zip::OutputStream.write_buffer do |zip|
      if count
        zip.put_next_entry('index.csv')
        zip.write("envelope_id,subject,status,sender_email,completed_at\n")
        count.times do |i|
          zip.write("e#{i},Order #{i},completed,former@example.test,2026-10-01T15:00:00Z\n")
        end
      end
      (count || 1).times do |i|
        %w[Agreement.pdf Summary.pdf].each do |name|
          zip.put_next_entry(count ? "e#{i}/#{name}" : name)
          zip.write(pdf)
        end
      end
    end.string
  end

  def file(bytes)
    Rack::Test::UploadedFile.new(StringIO.new(bytes), 'application/zip', true, original_filename: 'contracts.zip')
  end

  def step
    ContractWizardJob.new.perform(batch.id, batch.reload.generation)
    batch.reload
    expect(batch.failure).to be_nil
    expect(batch.settings['attempts']).to be_nil
  end

  def review
    get url
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css('input[name=stamp]')['value']
  end

  it 'uses only the workspace app for sign-in and token refresh and requires reconnection on rotation' do
    secret = SecureRandom.hex(32)
    id = SecureRandom.uuid
    workspace = account.uuid
    patch docusign_settings_signing_path, params: { workspace:, docusign_id: id, docusign_secret: secret }
    config = account.encrypted_configs.find_by!(key: ContractArchive::DocusignApp::KEY)
    expect(config.value_before_type_cast.include?(secret)).to be(false)
    expect(config.inspect.include?(secret)).to be(false)
    expect(ContractArchive::Docusign.enabled?(create(:account, external_id: 'elsewhere'))).to be(false)
    get settings_signing_path
    expect(response.body).to include('Go to import wizard')
    expect(response.body.include?(secret)).to be(false)
    get new_contract_path
    expect(response.body).to include('Connect DocuSign')
    post connect_contract_wizards_path, params: { fallback: 'importer' }
    uri = URI(response.location)
    query = URI.decode_www_form(uri.query).to_h
    expect(uri.host).to eq('account.docusign.com')
    expect(query['client_id'] == id).to be(true)
    expect(query['redirect_uri']).to eq(ContractArchive::DocusignApp.callback)
    expect(response.location.include?(secret)).to be(false)
    auth = 'https://account.docusign.com/oauth'
    keys = { access_token: SecureRandom.hex(32), refresh_token: SecureRandom.hex(32), expires_in: 30 }
    token = stub_request(:post, "#{auth}/token").with(basic_auth: [id, secret]).to_return(body: keys.to_json)
    accounts = [{ account_id: 'acme', account_name: 'Acme', base_uri: 'https://na.docusign.net' }]
    stub_request(:get, "#{auth}/userinfo").to_return(body: { accounts: }.to_json)
    get callback_contract_wizards_path, params: { state: query['state'], code: SecureRandom.hex(32) }
    expect(response.headers['Referrer-Policy']).to eq('no-referrer')
    expect(batch.reload.phase).to eq('choose')
    expect(token).to have_been_requested.twice
    patch docusign_settings_signing_path, params: { workspace:, docusign_id: id, docusign_secret: SecureRandom.hex(32) }
    expect { ContractArchive::Docusign.new(batch) }.to raise_error(ContractArchive::Docusign::Reconnect)
    patch docusign_settings_signing_path, params: { workspace:, remove: '1' }
    expect(ContractArchive::Docusign.enabled?(account)).to be(false)
    get new_contract_path
    expect(response.body).to include('Set up DocuSign')
  end

  def authorize_connection
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    %w[DOCUSIGN_CLIENT_ID DOCUSIGN_CLIENT_SECRET].each do |name|
      value = SecureRandom.hex(32)
      allow(ENV).to receive(:[]).with(name).and_return(value)
      allow(ENV).to receive(:fetch).with(name).and_return(value)
    end
    allow(ENV).to receive(:[]).with('DOCUSIGN_SANDBOX').and_return('true')
    callback = 'https://example.test/contracts/imports/callback'
    allow(ENV).to receive(:[]).with('DOCUSIGN_REDIRECT_URI').and_return(callback)
    allow(ENV).to receive(:fetch).with('DOCUSIGN_REDIRECT_URI').and_return(callback)
    post '/contracts/imports/connect', params: { fallback: 'importer' }
    expect(URI(response.location).host).to eq('account-d.docusign.com')
    URI.decode_www_form(URI(response.location).query).to_h.fetch('state')
  end

  def connect
    state = authorize_connection
    auth = 'https://account-d.docusign.com/oauth'
    keys = { access_token: SecureRandom.hex(32), refresh_token: SecureRandom.hex(32), expires_in: 3600 }
    accounts = [{ account_id: 'acme', account_name: 'Acme', base_uri: 'https://demo.docusign.net' },
                { account_id: 'bad', account_name: 'Invalid', base_uri: 'https://demo.docusign.net.example.test' }]
    stub_request(:post, "#{auth}/token").to_return(body: keys.to_json)
    stub_request(:get, "#{auth}/userinfo").to_return(body: { accounts: }.to_json)
    get '/contracts/imports/callback', params: { state:, code: SecureRandom.hex(32) }
    expect(response.headers['Referrer-Policy']).to eq('no-referrer')
    expect(batch.reload.phase).to eq('choose')
    expect(batch.connection_before_type_cast.include?(keys[:access_token])).to be(false)
    follow_redirect!
    expect(response.headers['Referrer-Policy']).to eq('same-origin')
    expect(response.body).to include('Acme')
    expect(response.body).not_to include('Invalid (bad)')
    post "#{url}/choose", params: { account_id: 'acme', from: '2000-01-01', fallback: 'importer' }
    expect(batch.reload.phase).to eq('scanning')
  end

  def envelope(id, email)
    { envelopeId: id, status: 'completed', sender: { email: }, emailSubject: "=Order #{id}",
      completedDateTime: '2024-05-26T11:43:59Z', recipients: { signers: [{ email: 'signed@example.test' }] } }
  end

  def page_of(rows, position, total)
    stub_request(:get, api).with(query: hash_including('start_position' => position.to_s, 'status' => 'completed'))
                           .to_return(body: { envelopes: rows, totalSetSize: total.to_s }.to_json)
  end

  it 'reads multiple pages, verifies the reviewed owners, pauses on limits, then resumes without duplicating' do
    connect
    page_of([envelope('first', 'Member@example.test')], 0, 2)
    page_of([envelope('next', nil)], 1, 2)
    step
    expect(batch.cursor).to eq(1)
    step
    expect(batch.phase).to eq('review')
    stamp = review
    expect(response.body).to include('Sender email missing', 'member@example.test', admin.email)
    get "#{url}/report"
    expect(response.body).to include('pending,member@example.test,matched', 'pending,admin@example.test,unmatched')
    post "#{url}/change_fallback", params: { fallback: 'member' }
    post "#{url}/approve", params: { stamp: }
    expect(batch.reload.phase).to eq('review')
    post "#{url}/change_fallback", params: { fallback: 'importer' }
    post "#{url}/approve", params: { stamp: review }
    expect(batch.reload.phase).to eq('publishing')
    first = stub_request(:get, "#{api}/first/documents/archive").to_return(body: archive)
    stub_request(:get, "#{api}/next/documents/archive").to_return(status: 429, headers: { 'Retry-After' => '5' })
                                                       .then.to_return(body: archive)
    step
    expect(batch.retry_at).to be_future
    expect(batch.counts).to eq('imported' => 1, 'pending' => 1)
    get url
    expect(response.body).to include('Waiting to retry')
    travel 6.seconds
    step
    expect(first).to have_been_requested.once
    expect(batch.phase).to eq('done')
    expect(batch.connection).to be_nil
    expect(ImportedContract.find_by!(envelope_id: 'first').owner_subject).to eq('member')
    expect(ImportedContract.find_by!(envelope_id: 'next')).to have_attributes(owner_subject: 'importer',
                                                                              needs_review: true)
    expect(ContractAssignment.count).to eq(2)
    get "#{url}/report"
    expect(response.body).to include("'=Order first", 'imported', 'fallback')
  end

  it 'rejects a stale state without exchanging a code or exposing the connection to another administrator' do
    authorize_connection
    get '/contracts/imports/callback', params: { state: 'expired' }
    expect(batch.reload.phase).to eq('starting')
    reset!
    sign_in create(:user, account:, platform_subject: 'other')
    get url
    expect(response).to have_http_status(:not_found)
    get "#{url}/report"
    expect(response).to have_http_status(:not_found)
  end

  it 'checks offsets and resumes the same ZIP, even after a repeated request' do
    bytes = archive(2)
    stub_const('ContractArchive::Upload::CHUNK', bytes.size - 10)
    data = { size: bytes.size, fingerprint: Digest::SHA256.hexdigest(bytes), fallback: 'importer' }
    post '/contracts/imports/upload', params: data, as: :json
    part = response.parsed_body.fetch('part')
    post part, params: { file: file(bytes), offset: 10 }, headers: { accept: 'application/json' }
    expect(response).to have_http_status(:unprocessable_content)
    2.times { post part, params: { file: file(bytes[0...-10]), offset: 0 } }
    post '/contracts/imports/upload', params: data, as: :json
    expect(response.parsed_body.fetch('offset')).to eq(bytes.size - 10)
    expect(ContractImport.count).to eq(1)
    post part, params: { file: file(bytes.last(10)), offset: bytes.size - 10 }
    expect(batch.reload.phase).to eq('scanning')
    expect(batch.parts.count).to eq(2)
    step
    expect(batch.counts).to eq('pending' => 2)
    post "#{url}/approve", params: { stamp: review }
    step
    expect(batch.phase).to eq('done')
    expect(ImportedContract.last.originals.first.download).to eq(pdf)
    expect(ImportedContract.last.needs_review).to be(true)
    expect(batch.parts.count).to eq(0)
    get url
    expect(response.body).to include('Import complete', '2 imported')
  end

  it 'leaves successful envelopes alone on a partial failure and retries only unfinished ones' do
    connect
    page_of([envelope('one', nil), envelope('two', nil)], 0, 2)
    step
    post "#{url}/approve", params: { stamp: review }
    first = stub_request(:get, "#{api}/one/documents/archive").to_return(body: archive)
    stub_request(:get, "#{api}/two/documents/archive").to_return(body: 'invalid').then.to_return(body: archive)
    ContractWizardJob.new.perform(batch.id, batch.reload.generation)
    expect(batch.reload.counts).to eq('imported' => 1, 'failed' => 1)
    get url
    expect(response.body).to include('Retry unfinished envelopes', 'Order two')
    post "#{url}/resume"
    step
    expect(first).to have_been_requested.once
    expect(batch.counts).to eq('imported' => 2)
    expect(batch.phase).to eq('done')
  end

  it 'requires a new connection to the same account after DocuSign revokes access' do
    connect
    stub_request(:get, api).with(query: hash_including('start_position' => '0')).to_return(status: 401)
    ContractWizardJob.new.perform(batch.id, batch.generation)
    expect(batch.reload.connection).to be_nil
    get url
    expect(response.body).to include('Reconnect DocuSign')
    post '/contracts/imports/connect', params: { batch_id: batch.id }
    state = URI.decode_www_form(URI(response.location).query).to_h.fetch('state')
    get '/contracts/imports/callback', params: { state:, code: SecureRandom.hex(32) }
    expect(batch.reload).to have_attributes(phase: 'scanning', failure: nil)
    page_of([envelope('one', nil)], 0, 1)
    step
    expect(batch.phase).to eq('review')
  end

  it 'resumes a lost worker from the same account, clearing credentials on expiry' do
    connect
    page_of([envelope('one', nil)], 0, 1)
    ContractWizardJob.new.perform(batch.id, batch.generation, 'watchdog')
    expect(batch.reload.phase).to eq('scanning')
    travel 11.minutes
    ContractWizardJob.new.perform(batch.id, batch.generation, 'watchdog')
    expect(batch.reload.phase).to eq('review')
    allow(ContractArchive::Directory).to receive(:for).and_return(nil)
    get url
    expect(response.body).to include('Refresh the Studio member list')
    post "#{url}/approve", params: { stamp: 'stale' }
    expect(batch.reload.phase).to eq('review')
    travel 25.hours
    ExpireContractWizardJob.new.perform(batch.id)
    expect(batch.reload).to have_attributes(phase: 'expired', connection: nil)
    reset!
    sign_in admin
    get url
    expect(response).to have_http_status(:not_found)
  end

  it 'skips already imported DocuSign IDs and never grants a member access to the receipt' do
    connect
    page_of([envelope('one', nil)], 0, 1)
    existing = ContractImport.workflow(admin, 'upload', 'importer')
    existing.imported_contracts.create!(account:, subject: 'One', envelope_id: 'one', completed_at: Time.current,
                                        owner_subject: 'member', owner_email: 'member@example.test',
                                        source_digest: Digest::SHA256.hexdigest(pdf))
    step
    expect(batch.counts).to eq('duplicate' => 1)
    post "#{url}/approve", params: { stamp: review }
    step
    expect(batch.phase).to eq('done')
    expect(ImportedContract.sole.owner_subject).to eq('member')
    reset!
    sign_in create(:user, account:, role: User::MEMBER_ROLE, platform_subject: 'member')
    get url
    expect(response).to redirect_to('/')
    get "#{url}/report"
    expect(response).to redirect_to('/')
  end

  it 'lets the super admin stage, reset and review one cross-org sender without granting early access' do
    org = { 'tenant' => 'other', 'name' => 'Legal', 'members' => [{ 'sub' => 'lee', 'email' => 'lee@example.test' }] }
    managed = ContractArchive::Directory.new([{ 'sub' => 'importer', 'email' => admin.email }],
                                             assignments: { 'source' => 'Sales', 'orgs' => [org] })
    allow(ContractArchive::Directory).to receive(:for).and_return(managed)
    ContractArchive::Upload.single(admin, 'importer', file(archive(2)))
    step
    original = review
    expect(response.body).to include('Assign a sender', 'Legal')
    mapping = { sender: 'former@example.test', owner_tenant: 'other', owner: 'lee' }
    post "#{url}/map_sender", params: mapping
    expect(review).not_to eq(original)
    expect(response.body).to include('lee@example.test', 'Legal')
    post "#{url}/approve", params: { stamp: original }
    expect(batch.reload.phase).to eq('review')
    post "#{url}/map_sender", params: { sender: mapping[:sender], reset: '1' }
    expect(review).to eq(original)
    post "#{url}/map_sender", params: mapping
    stamp = review
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    post "#{url}/approve", params: { stamp: }
    expect(batch.reload.phase).to eq('review')
    expect(ImportedContract.count).to eq(0)
    allow(ContractArchive::Directory).to receive(:for).and_return(managed)
    post "#{url}/approve", params: { stamp: }
    step
    expect(ImportedContract.where(owner_tenant: 'other', owner_subject: 'lee').count).to eq(2)
    expect(ContractAssignment.where(owner_org_name: 'Legal', reason: 'manual').count).to eq(2)
  end

  it 'imports a single export of a thousand envelopes in automatic batches' do
    post '/contracts/preview', params: { archive: file(archive(1001)), fallback: 'importer' }
    expect(response).to redirect_to(url)
    step
    expect(batch.phase).to eq('review')
    expect(batch.counts).to eq('pending' => 1001)
    post "#{url}/approve", params: { stamp: review }
    step
    expect(batch.counts).to eq('imported' => 20, 'pending' => 981)
    expect(ContractWizardJob.jobs).not_to be_empty
    50.times { step }
    expect(batch.phase).to eq('done')
    expect(batch.counts).to eq('imported' => 1001)
    expect(ImportedContract.where(owner_subject: 'importer', needs_review: true).count).to eq(1001)
    expect(ContractAssignment.count).to eq(1001)
    get "#{url}/report"
    expect(CSV.parse(response.body).size).to eq(1002)

    get '/contracts', params: { review: '1' }
    expect(response.body).to include('former@example.test (1001)')
    post '/contracts/reassign', params: { sender: 'former@example.test', owner: 'member' }
    expect(response.body).to include('Showing 10 of 1001')
    proof = Nokogiri::HTML(response.body).at_css('input[name=transfer]')['value']
    post '/contracts/reassign', params: { transfer: proof }
    expect(ImportedContract.where(owner_subject: 'member', needs_review: false).count).to eq(1001)
    expect(ContractAssignment.where(reason: 'reassigned').count).to eq(1001)
    post '/contracts/reassign', params: { transfer: proof }
    expect(flash[:alert]).to include('changed')
  end
end
