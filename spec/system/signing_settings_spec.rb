# frozen_string_literal: true

RSpec.describe 'Signing settings' do
  let(:account) { create(:account, name: 'Northwind', external_id: 'northwind') }
  let(:admin) { create(:user, account:, platform_subject: 'admin') }

  before do
    allow(Docuseal).to receive(:multitenant?).and_return(true)
    Accounts.create_initial_configs(account)
    sign_in admin
  end

  after { page.current_window.resize_to(1200, 800) }

  it 'opens setup from the import wizard and saves reminders and reviewed disclosure text separately' do
    directory = ContractArchive::Directory.new([{ 'sub' => 'admin', 'email' => admin.email }])
    allow(ContractArchive::Directory).to receive(:for).and_return(directory)
    visit new_contract_path
    click_link 'Set up DocuSign'
    expect(page).to have_field('Secret key', type: 'password')
    expect(page).to have_text('Manage signing for Northwind')
    check 'Automatic email reminders'
    check 'Enforce signing order'
    fill_in 'First reminder (days)', with: 2
    click_button 'Save recipient settings'
    expect(page).to have_text('Signing and reminder settings saved.')
    expect(page).to have_checked_field('Enforce signing order')
    expect(page).to have_field('First reminder (days)', with: '2')
    expect(page).to have_unchecked_field('Allow signers to delegate')
    find('summary', text: 'Prepare a draft').click
    fill_in 'Version', with: '1.0'
    fill_in 'Exact wording shown to signers', with: 'Example text for review.'
    click_button 'Save draft for review'
    expect(page).to have_text('Draft for review')
    expect(Submitters.signing_consent(account)).to be_nil
    check 'I confirm this wording', exact: false
    click_button 'Publish disclosure'
    expect(page).to have_text('Signers must accept version 1.0 before signing.')
    expect(Submitters.signing_consent(account)['text']).to eq('Example text for review.')
  end

  it 'keeps the redirect URI and controls usable on a narrow phone' do
    page.current_window.resize_to(375, 812)
    visit settings_signing_path
    expect(page).to have_text('Automatic email reminders')
    expect(page).to have_field('Integration key')
    expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= 375
  end
end
