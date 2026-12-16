# frozen_string_literal: true

require 'zip'

RSpec.describe 'Import signed contracts' do
  let(:account) { create(:account, name: 'Northwind', external_id: 'northwind') }
  let(:admin) { create(:user, account:, platform_subject: 'admin', email: 'alex@example.test') }
  let(:member) { { 'sub' => 'new', 'email' => 'jules@example.test' } }
  let(:directory) { ContractArchive::Directory.new([{ 'sub' => 'admin', 'email' => admin.email }, member]) }

  before do
    Accounts.create_initial_configs(account)
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    sign_in admin
  end

  after { page.current_window.resize_to(1200, 800) }

  def write_export(path)
    pdf = Rails.root.join('spec/fixtures/sample-document.pdf').binread
    Zip::OutputStream.open(path) do |zip|
      zip.put_next_entry('index.csv')
      zip.write("envelope_id,subject,status,sender_email,completed_at,signers,document,certificate\n")
      zip.write("abc,Customer agreement,completed,former@example.test,2026-10-01T15:00:00Z,Sam,order.pdf,proof.pdf\n")
      zip.put_next_entry('order.pdf')
      zip.write(pdf)
      zip.put_next_entry('proof.pdf')
      zip.write(pdf)
    end
  end

  it 'selects a single connected account by default and starts discovery' do
    batch = ContractImport.workflow(admin, 'docusign', 'admin')
    details = { 'account_id' => 'example', 'account_name' => 'Northwind' }
    batch.update!(phase: 'choose', settings: { 'accounts' => [details] })
    previous = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    visit contract_wizard_path(batch)
    expect(page).to have_select('account_id', selected: 'Northwind (example)')
    click_button 'Find completed envelopes'
    expect(page).to have_text('Checking completed envelopes')
    expect(batch.reload.settings['account']).to eq(details)
  ensure
    ActionController::Base.allow_forgery_protection = previous
  end

  it 'switches the member list by organization and reviews changes before importing' do
    org = { 'tenant' => 'other', 'name' => 'Finance',
            'members' => [{ 'sub' => 'riley', 'email' => 'riley@example.test' }] }
    signed = ContractArchive::Directory.new([{ 'sub' => 'admin', 'email' => admin.email }, member],
                                            assignments: { 'source' => 'Northwind', 'orgs' => [org] })
    allow(ContractArchive::Directory).to receive(:for).and_return(signed)
    batch = ContractImport.workflow(admin, 'docusign', 'admin')
    batch.update!(phase: 'review', settings: {})
    batch.items.create!(envelope_id: 'abc', sender_email: 'former@example.test', result: 'pending', details: {})
    visit contract_wizard_path(batch)
    find('summary', text: 'Assign a sender').click
    select 'former@example.test (1)', from: 'Original sender'
    select 'Finance', from: 'Organization'
    expect(page).to have_no_select('Member email', with_options: [admin.email])
    select 'riley@example.test', from: 'Member email'
    click_button 'Update preview'
    expect(page).to have_text('Owner · riley@example.test')
    expect(page).to have_text('Finance')
    expect(batch.reload.phase).to eq('review')
    expect(ImportedContract.count).to eq(0)
  end

  it 'sends one file in chunks, shows progress and reviews the grouped owners before publishing' do
    stub_const('ContractArchive::Upload::CHUNK', 8192)
    allow(ContractArchive::Docusign).to receive(:enabled?).and_return(true)
    visit new_contract_path
    expect(page).to have_button('Connect DocuSign')
    Tempfile.create(['agreements', '.zip']) do |file|
      write_export(file.path)
      attach_file('archive', file.path)
      click_button 'Preview import'
      expect(page).to have_text('Checking completed envelopes')
    end
    batch = ContractImport.last
    expect(batch.parts.count).to be > 1
    ContractWizardJob.new.perform(batch.id, batch.generation)
    click_link 'Refresh progress'
    expect(page).to have_text('former@example.test')
    expect(page).to have_text('1 contract for the fallback owner')
    expect(page).to have_text(admin.email)
    page.current_window.resize_to(390, 844)
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
    click_button 'Import 1 contract'
    expect(page).to have_text('Importing signed contracts')
    ContractWizardJob.new.perform(batch.id, batch.reload.generation)
    click_link 'Refresh progress'
    expect(page).to have_text('Import complete')
    expect(page).to have_link('Download report (CSV)')
    expect(ImportedContract.last.owner_subject).to eq('admin')
  end

  it 'reviews an unmatched record, then assigns it to a member who has never opened Sign' do
    visit templates_path
    click_link 'Signed contracts'
    click_link 'Import contracts'
    expect(page).to have_select('fallback', selected: admin.email)

    Tempfile.create(['agreements', '.zip']) do |file|
      write_export(file.path)
      attach_file('archive', file.path)
      click_button 'Preview import'
      expect(page).to have_text('Fallback owner')
      click_button 'Import 1 contract'
      expect(page).to have_text('Customer agreement')
    end

    page.current_window.resize_to(390, 844)
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
    check 'Select this page'
    expect(page).to have_text('1 selected')
    expect(find('input[name="contracts[]"]')).to be_checked
    select member['email'], from: 'owner'
    click_button 'Review transfer'
    expect(page).to have_text('Transfer 1 contract to jules@example.test?')
    click_button 'Confirm transfer'
    click_link 'Customer agreement'
    expect(page).to have_text('Certificate of completion')
    expect(page).to have_text('Manual transfer')
    expect(page.evaluate_script('document.documentElement.scrollWidth <= window.innerWidth')).to be(true)
    expect(ImportedContract.last.owner_subject).to eq('new')
  end
end
