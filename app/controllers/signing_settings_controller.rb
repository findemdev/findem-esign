# frozen_string_literal: true

class SigningSettingsController < ApplicationController
  before_action :authorize_settings!

  rescue_from SigningSettings::Invalid, ContractArchive::Invalid do |error|
    redirect_to settings_signing_path, alert: error.message, status: :see_other
  end

  def show
    @days = @settings.value(SigningSettings::REMINDERS)&.fetch('days')
    @active = Submitters.signing_consent(current_account)
    @draft = @settings.value(SigningSettings::DRAFT)
    @configured = ContractArchive::Docusign.enabled?(current_account)
    @import_url = import_url if @configured
  end

  def update
    change('rules', 'Signing and reminder settings saved.') do
      @settings.save_rules!(order: params[:order] == '1', delegate: params[:delegate] == '1',
                            reminders: params[:reminders] == '1', first: params[:first], second: params[:second])
    end
  end

  def logo
    change('logo', 'Signing logo updated.') do
      if params[:remove] == '1'
        @settings.remove(SigningSettings::LOGO)
      else
        @settings.save_logo!(params[:logo])
      end
    end
  end

  def disclosure
    change('disclosure', 'Disclosure settings saved.') do
      if params[:operation] == 'draft'
        @settings.save_draft!(params[:version], params[:disclosure])
      else
        @settings.change_disclosure!(params[:operation], params[:stamp], params[:confirmed] == '1')
      end
    end
  end

  def docusign
    change('docusign', 'DocuSign app settings updated.') do
      if params[:remove] == '1'
        current_account.encrypted_configs.where(key: ContractArchive::DocusignApp::KEY).destroy_all
      else
        ContractArchive::DocusignApp.configure!(current_account, params[:docusign_id], params[:docusign_secret])
      end
    end
  end

  private

  def import_url
    return new_contract_path if ContractArchive::Directory.for(current_user, session[:contract_directory])

    PlatformEntry.url_for(new_contract_path) || contracts_path
  end

  def authorize_settings!
    response.headers['Cache-Control'] = 'no-store'
    raise CanCan::AccessDenied if current_user != true_user

    authorize!(:manage, :signing_settings)
    @settings = SigningSettings.new(current_account)
  end

  def change(anchor, notice, &)
    raise CanCan::AccessDenied unless params[:workspace] == current_account.uuid

    current_account.with_lock(&)
    redirect_to settings_signing_path(anchor:), notice:, status: :see_other
  end
end
