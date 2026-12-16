# frozen_string_literal: true

class ContractsController < ApplicationController
  before_action :authorize_contracts!
  before_action :require_directory!, only: %i[new preview confirm reassign]

  rescue_from ActiveRecord::RecordNotFound, with: -> { head :not_found }

  rescue_from ContractArchive::Invalid do |error|
    path = action_name == 'preview' ? new_contract_path : contracts_path
    redirect_to path, alert: error.message, status: :see_other
  end

  def index
    load_imports if @admin
    scope = contracts.search(params[:q])
    scope = scope.where(needs_review: true) if params[:review] == '1'
    if params[:mine] == '1'
      scope = scope.where(owner_subject: current_user.platform_subject,
                          owner_tenant: [nil, current_account.external_id])
    end
    if @directory && params[:review] == '1'
      @senders = contracts.where(account_id: current_account.id, needs_review: true)
                          .where.not(sender_email: nil).group(:sender_email).count.sort
    end
    @pagy, @contracts = pagy(:offset, scope.recent, limit: 50)
  end

  def show
    @contract = contracts.find(params[:id])
    @admin &&= @contract.account_id == current_account.id
  end

  def download
    contract = contracts.find(params[:id])
    attachment = contract.originals_attachments.find(params[:attachment_id])
    bytes = attachment.download
    return head :unprocessable_content unless Digest::SHA256.hexdigest(bytes) == attachment.metadata['sha256']

    send_data bytes, filename: attachment.filename.to_s, type: 'application/pdf', disposition: 'attachment'
  end

  def new
    first = current_account.contract_imports.where.not(confirmed_at: nil).order(:confirmed_at, :id)
    @fallback = first.pick(:fallback_subject)
    return if @directory.members.key?(@fallback)

    @fallback = @directory.primary_owner || current_user.platform_subject
  end

  def sample
    require 'csv'

    send_data CSV.generate_line(ContractArchive::Export::HEADERS), type: 'text/csv', filename: 'index.csv'
  end

  def preview
    import = ContractArchive::Import.new(current_user, @directory, params[:fallback])
    upload = params[:archive]
    if upload.is_a?(ActionDispatch::Http::UploadedFile) && ContractArchive::Export.background?(upload.tempfile.path)
      wizard = ContractArchive::Upload.single(current_user, params[:fallback], upload)
      return redirect_to contract_wizard_path(wizard), status: :see_other
    end
    @batch = import.preview!(params[:archive])
    @rows = import.rows
  end

  def confirm
    batch = ContractImport.for(current_user).find(params[:batch_id])
    count = ContractArchive::Import.new(current_user, @directory, batch.fallback_subject).confirm!(batch)
    notice = count ? "Imported #{helpers.pluralize(count, 'contract')}." : 'Import started.'
    redirect_to contracts_path, notice:, status: :see_other
  end

  def cancel
    batch = ContractImport.for(current_user).find(params[:batch_id])
    batch.with_lock { batch.destroy! unless batch.queued_at? }
    redirect_to contracts_path, notice: 'Preview discarded.', status: :see_other
  end

  def reassign
    transfer = ContractArchive::Transfer.new(current_user, @directory)
    @destination = @directory.destinations[params[:owner_tenant]]&.source_name
    if params[:transfer].present?
      count, email = transfer.confirm(params[:transfer])
      redirect_to contracts_path, notice: "Assigned #{helpers.pluralize(count, 'contract')} to #{email}.",
                                  status: :see_other
    elsif params.key?(:sender)
      @sender = params[:sender]
      @email, @records, @transfer, @total = transfer.preview_sender(params[:owner], @sender, params[:owner_tenant])
    else
      @email, @records, @transfer = transfer.preview(params[:owner], params[:contracts], params[:owner_tenant])
    end
  end

  private

  def load_imports
    @wizards = ContractImport.owned_by(current_user).where.not(source: nil).where.not(phase: %w[expired discarded])
                             .order(Arel.sql("CASE WHEN phase = 'done' THEN 1 ELSE 0 END"), updated_at: :desc)
                             .limit(10)
    @last_batch = current_account.contract_imports.where(actor_subject: current_user.platform_subject, source: nil)
                                 .where(queued_at: 1.day.ago..).order(queued_at: :desc).first
  end

  def contracts
    ImportedContract.accessible_by(current_ability, :read).joins(:account).merge(Account.active)
  end

  def authorize_contracts!
    response.headers['Cache-Control'] = 'no-store'
    raise CanCan::AccessDenied if current_user != true_user

    authorize!(%w[index show download].include?(action_name) ? :read : :manage, ImportedContract)
    @admin = can?(:manage, ImportedContract)
    @directory = ContractArchive::Directory.for(current_user, session[:contract_directory]) if @admin
  end

  def require_directory!
    return if @directory

    redirect_to contracts_path, alert: 'Refresh workspace members in Studio before changing ownership.'
  end
end
