# frozen_string_literal: true

require 'zip'
require 'csv'

RSpec::Matchers.define_negated_matcher :not_change_archive, :change
describe 'Signed contract archive' do
  let(:account) { create(:account, external_id: 'studio-a') }
  let(:admin) { create(:user, account:, platform_subject: 'importer', email: 'admin@example.test') }
  let(:member) { create(:user, account:, platform_subject: 'member', role: User::MEMBER_ROLE) }
  let(:other) { create(:user, account:, platform_subject: 'other', role: User::MEMBER_ROLE) }
  let(:directory) do
    people = [admin, member, other].map { |u| { 'sub' => u.platform_subject, 'email' => u.email } }
    ContractArchive::Directory.new(people + [{ 'sub' => 'future', 'email' => 'new@example.test' }])
  end
  let(:pdf) { Rails.root.join('spec/fixtures/sample-document.pdf').binread }
  let(:time) { '2024-05-26T11:43:59-07:00' }
  let(:rows) do
    [['one', 'First agreement', 'Completed', " #{member.email.upcase} ", time, 'Jules <signed@example.test>'],
     ['two', 'Second agreement', 'completed', 'left@example.test', time, 'Other'],
     ['three', 'Third agreement', 'completed', 'new@example.test', time, 'Sam']]
  end

  before do
    Accounts.create_initial_configs(account)
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    reset!
    sign_in(admin)
  end

  def archive(data = rows, files: nil)
    upload = Tempfile.new(['history', '.zip'])
    upload.binmode
    csv = CSV.generate do |out|
      out << ['Envelope ID', 'Subject', 'Status', 'Envelope Sender Email', 'Completed Date', 'Signers']
      data.each { |row| out << row }
    end
    files ||= data.pluck(0).uniq.flat_map { |id| ["#{id}/Signed.pdf", "#{id}/Summary.pdf"] }.index_with { pdf }
    Zip::OutputStream.open(upload.path) do |zip|
      zip.put_next_entry('index.csv')
      zip.write(csv)
      files.each do |name, bytes|
        zip.put_next_entry(name)
        zip.write(bytes)
      end
    end
    Rack::Test::UploadedFile.new(upload.path, 'application/zip', true)
  end

  def preview(upload = archive)
    post '/contracts/preview', params: { archive: upload, fallback: admin.platform_subject }
  end

  def confirm
    post '/contracts/confirm', params: { batch_id: ContractImport.last.id }
  end

  def selection(records)
    records.map { |r| "#{r.id}:#{r.updated_at.iso8601(6)}" }
  end

  def review(records, owner)
    post '/contracts/reassign', params: { contracts: selection(records), owner: }
    expect(response).to have_http_status(:ok)
    Nokogiri::HTML(response.body).at_css('input[name=transfer]')['value']
  end

  it 'previews and imports originals without signing, inviting, emailing or provisioning anyone' do
    get '/contracts/new'
    expect(response.body).to include('Preview import', admin.email)
    get '/contracts/sample'
    expect(response.body).to include('envelope_id')
    expect { preview }.not_to change(ImportedContract, :count)
    expect(response.body).to include('3 new contracts', 'Fallback owner', member.email, admin.email, 'new@example.test')
    expect { confirm }.to change(ImportedContract, :count).by(3)
                         .and change(ContractAssignment, :count).by(3)
                         .and not_change_archive(Submission, :count)
                         .and not_change_archive(Template, :count)
                         .and not_change_archive(User, :count)
                         .and not_change_archive(ActionMailer::Base.deliveries, :size)
    expect(response).to redirect_to('/contracts')
    expect(ContractImport.last.archive).not_to be_attached
    first, second, third = ImportedContract.order(:id).last(3)
    expect(first).to have_attributes(owner_subject: 'member', completed_at: Time.iso8601(time), needs_review: false)
    expect(second).to have_attributes(owner_subject: 'importer', needs_review: true, sender_email: 'left@example.test')
    expect(third.owner_subject).to eq('future')
    expect(first.originals.size).to eq(2)
    expect(first.originals.last.metadata['certificate']).to be(true)
    get '/contracts', params: { review: '1' }
    expect(response.body).to include('Second agreement')
    expect(response.body).not_to include('First agreement')
    get '/contracts', params: { q: 'SIGNED@EXAMPLE' }
    expect(response.body).to include('First agreement')
    expect(response.body).not_to include('Second agreement')
    get contract_path(first)
    expect(response.body).to include('Summary.pdf', 'Certificate of completion', 'Sender matched')
    reset!
    sign_in(member)
    get '/contracts'
    expect(response.body).to include('First agreement')
    expect(response.body).not_to include('Second agreement', 'Third agreement', 'Review transfer')
    get download_contract_path(first, first.originals.first)
    expect(response.body.b).to eq(pdf)
    expect(response.headers['Cache-Control']).to include('no-store')
    get download_contract_path(first, second.originals.first)
    expect(response).to have_http_status(:not_found)
    get ActiveStorage::Blob.proxy_path(first.originals.first.blob)
    expect(response).to have_http_status(:not_found)
    reset!
    sign_in(create(:user, account:, email: 'new@example.test', platform_subject: 'future', role: User::MEMBER_ROLE))
    get contract_path(third)
    expect(response.body).to include('Third agreement')
  end

  it 'moves a selection only after confirmation, keeps history and never resets it on reimport' do
    preview
    confirm
    first, second = ImportedContract.order(:id).first(2)
    proof = review([first, second], 'other')
    stale = review([first], 'future')
    expect(first.reload.owner_subject).to eq('member')
    post '/contracts/reassign', params: { transfer: proof }
    expect(first.reload.owner_subject).to eq('other')
    expect(second.reload).to have_attributes(owner_subject: 'other', needs_review: false)
    expect(second.contract_assignments.order(:id).pluck(:owner_subject)).to eq(%w[importer other])
    post '/contracts/reassign', params: { transfer: stale }
    expect(flash[:alert]).to include('changed')
    expect { preview }.not_to change(ContractImport, :count)
    expect(response.body).to include('Already imported')
    expect(first.reload.owner_subject).to eq('other')
    reset!
    sign_in(member)
    get download_contract_path(first, first.originals.first)
    expect(response).to have_http_status(:not_found)
    post '/contracts/reassign', params: { contracts: selection([first]), owner: 'member' }
    expect(response).to redirect_to('/')
    reset!
    sign_in(other)
    get download_contract_path(first, first.originals.first)
    expect(response.body.b).to eq(pdf)
  end

  it 'rejects other workspaces, absent members, unbound admins and expired directories' do
    preview
    confirm
    contract = ImportedContract.last
    post '/contracts/reassign', params: { contracts: selection([contract]), owner: 'outsider' }
    expect(flash[:alert]).to include('active workspace')
    reset!
    sign_in(create(:user, account: create(:account, external_id: 'studio-b'), platform_subject: 'importer'))
    get contract_path(contract)
    expect(response).to have_http_status(:not_found)
    post '/contracts/reassign', params: { contracts: selection([contract]), owner: 'member' }
    expect(flash[:alert]).to include('changed')
    reset!
    sign_in(create(:user, account:))
    get '/contracts'
    expect(response).to redirect_to('/')
    reset!
    sign_in(member)
    get '/contracts/new'
    expect(response).to redirect_to('/')
    reset!
    sign_in(admin)
    allow(ContractArchive::Directory).to receive(:for).and_return(nil)
    expect { preview }.not_to change(ContractImport, :count)
    expect(flash[:alert]).to include('Refresh')
  end

  it 'rejects incomplete, corrupt, unclaimed or contradictory exports before staging' do
    pending = rows.first.dup
    pending[2] = 'Sent'
    preview(archive([pending]))
    expect(flash[:alert]).to include('completed')
    preview(archive([rows.first], files: { 'one/Signed.pdf' => pdf }))
    expect(flash[:alert]).to include('certificate')
    files = { 'one/Signed.pdf' => 'invalid', 'one/Summary.pdf' => pdf }
    preview(archive([rows.first], files:))
    expect(flash[:alert]).to include('Expected a PDF')
    preview(archive([rows.first], files: files.merge('one/Signed.pdf' => pdf, 'orphan.pdf' => pdf)))
    expect(flash[:alert]).to include('unclaimed')
    preview(archive([rows.first, rows.last.dup.tap { |row| row[0] = 'one' }]))
    expect(flash[:alert]).to include('Conflicting')
    expect(ContractImport.count).to eq(0)
  end

  it 'discards previews, expires forgotten uploads and refuses a changed export for a known envelope' do
    preview
    post '/contracts/cancel', params: { batch_id: ContractImport.last.id }
    expect(ContractImport.count).to eq(0)
    preview
    ExpireContractImportJob.new.perform(ContractImport.last.id)
    expect(ContractImport.count).to eq(0)
    preview
    confirm
    rows.first[1] = 'Different contract'
    preview
    expect(flash[:alert]).to include('different contents')
    expect(ImportedContract.count).to eq(3)
  end

  it 'publishes a large batch only once in the background and keeps its designated fallback across admins' do
    data = Array.new(50) { |i| ["envelope-#{i}", "Order #{i}", 'completed', member.email, time, 'Alex'] }
    preview(archive(data))
    expect { confirm }.to change(PublishContractImportJob.jobs, :size).by(1)
    expect(ImportedContract.count).to eq(0)
    batch = ContractImport.last
    get '/contracts'
    expect(response.body).to include('Importing 50 contracts')
    PublishContractImportJob.new.perform(batch.id)
    expect(ImportedContract.count).to eq(50)
    expect(ContractAssignment.count).to eq(50)
    expect(batch.reload).to be_confirmed_at
    expect { PublishContractImportJob.new.perform(batch.id) }.not_to change(ContractAssignment, :count)
    other.update!(role: User::ADMIN_ROLE)
    reset!
    sign_in(other)
    get '/contracts/new'
    expect(Nokogiri::HTML(response.body).at_css('#fallback option[selected]')['value']).to eq('importer')
  end

  it 'never publishes a partial batch when another import wins a race' do
    preview
    loser = ContractImport.last
    preview(archive([rows.last]))
    confirm
    post '/contracts/confirm', params: { batch_id: loser.id }
    expect(loser.reload.failure).to include('changed')
    expect(ImportedContract.pluck(:envelope_id)).to eq(['three'])
    expect(ContractAssignment.count).to eq(1)
  end

  it 'refuses ownership changes between review and approval' do
    preview
    changed = directory.members.except('future').map { |sub, email| { 'sub' => sub, 'email' => email } }
    allow(ContractArchive::Directory).to receive(:for).and_return(ContractArchive::Directory.new(changed))
    expect { confirm }.not_to change(ImportedContract, :count)
    expect(flash[:alert]).to include('changed')
  end

  it 'keeps all documents and signers together, including a blank sender that must fall back' do
    data = [rows.first, rows.first.dup]
    data.each { |row| row[3] = '' }
    data.last[5] = 'Second signer'
    files = { 'one/Terms.pdf' => pdf, 'one/Order.pdf' => pdf, 'one/Certificate of Completion.pdf' => pdf }
    preview(archive(data, files:))
    confirm
    expect(ImportedContract.count).to eq(1)
    record = ImportedContract.last
    expect(record).to have_attributes(owner_subject: 'importer', needs_review: true)
    expect(record.originals.size).to eq(3)
    expect(record.signers).to include('Jules', 'Second signer')
  end

  it 'refuses paths outside the envelope, invalid dates, oversized files and stale previews' do
    preview(archive([rows.first], files: { 'one/../wrong.pdf' => pdf, 'one/Summary.pdf' => pdf }))
    expect(flash[:alert]).to include('relative paths')
    invalid = rows.first.dup
    invalid[4] = '2026-02-30T10:00:00Z'
    preview(archive([invalid]))
    expect(flash[:alert]).to include('completion date')
    preview
    travel 31.minutes
    expect { confirm }.not_to change(ImportedContract, :count)
    expect(response).to have_http_status(:not_found)
    stub_const('ContractArchive::Export::MAX_BYTES', 1024)
    preview
    expect(flash[:alert]).to include('100 MB')
  end
end
