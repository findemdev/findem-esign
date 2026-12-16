# frozen_string_literal: true

describe 'Assigning archived contracts to a member in another organization' do
  let(:source) { create(:account, external_id: 'sales') }
  let(:destination) { create(:account, external_id: 'finance') }
  let(:admin) { create(:user, account: source, platform_subject: 'admin') }
  let(:assignee) do
    create(:user, account: destination, email: 'riley@example.test', platform_subject: 'riley', role: User::MEMBER_ROLE)
  end
  let(:local) { [{ 'sub' => 'admin', 'email' => admin.email }] }
  let(:roster) { [{ 'sub' => 'riley', 'email' => 'riley@example.test' }] }
  let(:assignments) do
    { 'source' => 'Sales', 'orgs' => [{ 'tenant' => 'finance', 'name' => 'Finance', 'members' => roster }] }
  end
  let(:directory) { ContractArchive::Directory.new(local, assignments:, tenant: 'sales') }
  let(:batch) { ContractImport.workflow(admin, 'upload', 'admin') }
  let(:record) { archived('order') }
  let(:target) { { owner_tenant: 'finance', owner: 'riley' } }

  before do
    [source, destination].each { |account| Accounts.create_initial_configs(account) }
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    login(admin)
  end

  def login(person)
    reset!
    sign_in person
  end

  def archived(name)
    batch.imported_contracts.create!(account: source, subject: name, envelope_id: name, completed_at: Time.current,
                                     owner_subject: 'admin', owner_email: admin.email, needs_review: true,
                                     sender_email: 'former@example.test', source_digest: Digest::SHA256.hexdigest(name))
  end

  def selection
    ["#{record.id}:#{record.updated_at.iso8601(6)}"]
  end

  def proof(params)
    post(reassign_contracts_path, params:)
    expect(response).to have_http_status(:ok), flash[:alert]
    Nokogiri::HTML(response.body).at_css('input[name=transfer]')['value']
  end

  def transfer(params)
    post reassign_contracts_path, params: { transfer: proof(params) }
  end

  it 'previews available destinations in an empty archive without a transfer form' do
    get contracts_path
    expect(response.body).to include('Check eligible members', 'Finance', 'riley@example.test')
    expect(Nokogiri::HTML(response.body).css('form contract-destination')).to be_empty
    expect(ContractAssignment.count).to eq(0)
  end

  it 'keeps files at source, grants only the specific destination user read access, then revokes it' do
    record.originals.attach(io: StringIO.new('signed'), filename: 'contract.pdf', content_type: 'application/pdf',
                            metadata: { sha256: Digest::SHA256.hexdigest('signed') })
    record.reload
    archived('unassigned')
    token = proof(target.merge(contracts: selection))
    expect(response.body).to include('riley@example.test', 'Finance', 'Sales')
    expect(record.reload.owner_tenant).to be_nil
    post reassign_contracts_path, params: { transfer: token, owner_tenant: 'elsewhere' }
    expect(record.reload).to have_attributes(account: source, owner_tenant: 'finance', owner_subject: 'riley')
    expect(record.contract_assignments.sole).to have_attributes(owner_tenant: 'finance', owner_org_name: 'Finance')
    login(assignee)
    get contracts_path
    expect(response.body).to include('Assigned to you from another organization')
    expect(response.body).not_to include('unassigned')
    get contract_path(record)
    expect(response.body).to include('contract.pdf')
    expect(response.body).not_to include('Review transfer', 'assigned this to')
    get download_contract_path(record, record.originals.first)
    expect(response.body.b).to eq('signed')
    post reassign_contracts_path, params: target.merge(contracts: selection)
    expect(response).to redirect_to('/')
    login(create(:user, account: destination, platform_subject: 'different-admin'))
    get contract_path(record)
    expect(response).to have_http_status(:not_found)
    get download_contract_path(record, record.originals.first)
    expect(response).to have_http_status(:not_found)
    login(create(:user, account: source, platform_subject: 'riley', role: User::MEMBER_ROLE,
                        email: assignee.email))
    get contract_path(record)
    expect(response).to have_http_status(:not_found)
    login(admin)
    transfer({ owner: 'admin', contracts: selection })
    expect(record.reload.owner_tenant).to be_nil
    login(assignee)
    get contract_path(record)
    expect(response).to have_http_status(:not_found)
  end

  it 'disallows a forged organization, an unlisted user, and a stale authority on confirmation' do
    post reassign_contracts_path, params: target.merge(contracts: selection, owner_tenant: 'stranger')
    expect(flash[:alert]).to include('active workspace')
    post reassign_contracts_path, params: target.merge(contracts: selection, owner: 'admin')
    expect(flash[:alert]).to include('active workspace')
    token = proof(target.merge(contracts: selection))
    allow(ContractArchive::Directory).to receive(:for).and_return(ContractArchive::Directory.new(local))
    post reassign_contracts_path, params: { transfer: token }
    expect(flash[:alert]).to be_present
    post reassign_contracts_path, params: target.merge(contracts: selection)
    expect(flash[:alert]).to be_present
    expect(record.reload.owner_tenant).to be_nil
    expect(record.contract_assignments).to be_empty
  end

  it 'binds every sender-wide transfer to the original reviewed set and logs the destination' do
    record
    params = target.merge(sender: 'former@example.test')
    stale = proof(params)
    archived('second')
    post reassign_contracts_path, params: { transfer: stale }
    expect(flash[:alert]).to include('changed')
    transfer(params)
    expect(ImportedContract.where(owner_tenant: 'finance', needs_review: false).count).to eq(2)
    expect(ContractAssignment.where(owner_tenant: 'finance', actor_subject: 'admin').count).to eq(2)
  end
end
