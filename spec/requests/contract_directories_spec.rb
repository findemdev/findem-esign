# frozen_string_literal: true

require 'jwt'

describe 'Studio contract directory' do
  let(:account) { create(:account, external_id: 'org') }
  let(:admin) { create(:user, account:, platform_subject: 'owner') }
  let(:signing_key) { SecureRandom.hex(32) }
  let(:jti) { SecureRandom.urlsafe_base64(24) }
  let(:claims) { { tenant: account.external_id, sub: admin.platform_subject, jti:, iat: Time.current.to_i } }
  let(:members) do
    [{ sub: 'owner', email: admin.email }, { sub: 'u1', email: 'new@example.test', primary_owner: true },
     { sub: 'u2', email: 'duplicate@example.test' }, { sub: 'u3', email: 'DUPLICATE@example.test' }]
  end

  before do
    Accounts.create_initial_configs(account)
    allow(Docuseal).to receive_messages(platform_api_token: signing_key, ats_platform_api_token: nil)
    allow(PlatformSessions).to receive(:claim_once).and_return(true)
    cache = {}
    allow(Sidekiq).to receive(:redis).and_yield(lambda do |command, key, *args|
      next cache[key] if command == 'GET'
      next if cache.key?(key)

      cache[key] = args.first
      'OK'
    end)
  end

  def publish(payload, key: signing_key)
    body = payload.to_json
    signature = OpenSSL::HMAC.hexdigest('SHA256', key, "findem-sign/directory/v1\n#{body}")
    post '/api/platform/contract_directory', params: body,
                                             headers: { 'Content-Type' => 'application/json',
                                                        'X-Sign-Directory' => signature }
  end

  it 'binds the active directory only to its workspace, admin and one hand-off' do
    publish(claims.merge(members:))
    expect(response).to have_http_status(:no_content)
    roster = ContractArchive::Directory.for(admin, jti)
    expect(roster.primary_owner).to eq('u1')
    expect(roster.match('NEW@example.test')).to eq('u1')
    expect(roster.match('duplicate@example.test')).to be_nil
    expect(ContractArchive::Directory.for(admin, 'other')).to be_nil
    expect(ContractArchive::Directory.for(create(:user, account:, platform_subject: 'u1'), jti)).to be_nil
    foreign = create(:user, account: create(:account, external_id: 'other'), platform_subject: 'owner')
    expect(ContractArchive::Directory.for(foreign, jti)).to be_nil

    payload = claims.merge(email: admin.email, role: 'admin', exp: Time.current.to_i + 60,
                           aud: PlatformSessions::AUDIENCE)
    get '/platform/session', params: { token: JWT.encode(payload, PlatformSessions.key, 'HS256'),
                                       next: '/contracts/new' }
    follow_redirect!
    expect(response.body).to include('new@example.test')
    expect(Nokogiri::HTML(response.body).at_css('#fallback option[selected]')['value']).to eq('u1')
    publish(claims.merge(members:))
    expect(response).to have_http_status(:unauthorized)
  end

  it 'refuses forged and stale lists' do
    publish(claims.merge(members:), key: SecureRandom.hex(32))
    expect(response).to have_http_status(:unauthorized)
    publish(claims.merge(members:, iat: 2.minutes.ago.to_i))
    expect(response).to have_http_status(:unauthorized)
    expect(ContractArchive::Directory.for(admin, jti)).to be_nil
  end
end
