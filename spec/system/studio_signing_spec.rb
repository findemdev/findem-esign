# frozen_string_literal: true

RSpec.describe 'Studio invitations' do
  let(:account) { create(:account, external_id: 'northwind', name: 'Northwind') }
  let(:admin) { create(:user, account:, platform_subject: 'alex', email: 'alex@example.test') }
  let(:template) do
    create(:template, account:, author: admin, name: 'Service agreement', submitter_count: 2,
                      only_field_types: %w[text date])
  end

  before do
    Accounts.create_initial_configs(account)
    allow(Accounts).to receive(:can_send_emails?).and_return(true)
  end

  after { page.current_window.resize_to(1200, 800) }

  it 'shows the required signing steps and distinguishes viewers in both recipient forms' do
    create(:account_config, account:, key: SigningSettings::ORDER, value: true)
    template.update!(submitters: template.submitters + [{ 'uuid' => SecureRandom.uuid, 'name' => 'Observer' }])
    sign_in admin
    visit new_template_submission_path(template)
    within('#email') do
      expect(page).to have_text('Signing order required')
      expect(page).to have_css('label', text: 'Step 1 First Party', normalize_ws: true)
      expect(page).to have_css('label', text: 'Step 2 Second Party', normalize_ws: true)
      expect(page).to have_css('label', text: 'View only Observer', normalize_ws: true)
      expect(page).to have_no_field('Invite in order')
    end
    find('label[for="option_detailed"]').click
    within('#detailed') do
      expect(page).to have_css('label', text: 'Step 2 Second Party', normalize_ws: true)
      expect(page).to have_css('label', text: 'View only Observer', normalize_ws: true)
    end
  end

  it 'updates the visible timing when the sender switches to simultaneous invitations' do
    sign_in admin
    visit new_template_submission_path(template)
    within('#email') do
      expect(page).to have_css('.sign-step', count: 2)
      uncheck 'Invite in order'
      expect(page).to have_no_css('.sign-step')
      expect(page).to have_text('Everyone gets an invitation at the same time.')
      check 'Invite in order'
      expect(page).to have_css('.sign-step', count: 2)
    end
  end

  it 'lets a mobile signer review the consequences before delegating' do
    create(:account_config, account:, key: SigningSettings::DELEGATE, value: true)
    submission = create(:submission, :with_submitters, template:, source: :invite, created_by_user: admin)
    fields = template.fields.each { |field| field['required'] = false if field['type'] == 'date' }
    submission.update!(template_fields: fields)
    page.current_window.resize_to(375, 812)
    visit submit_form_path(submission.submitters.first.slug)
    fill_in 'First Name', with: 'Jamie'
    click_button 'next'
    expect(page).to have_css('#complete_button_container .complete-button')
    expect(page).to have_button('Delegate')
    find('#delegate_button').click
    within('dialog[open]') do
      expect(page).to have_text('Your link will stop working immediately')
      expect(page).to have_field('email')
    end
  end
end
