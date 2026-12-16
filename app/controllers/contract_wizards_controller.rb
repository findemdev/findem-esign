# frozen_string_literal: true

require 'csv'

class ContractWizardsController < ContractsController
  before_action { authorize!(:manage, ImportedContract) }
  before_action :load_batch, except: %i[connect callback upload]
  before_action :require_directory!, only: %i[connect upload choose change_fallback map_sender approve resume]
  before_action :no_referrer

  rescue_from ContractArchive::Invalid do |error|
    if request.format.json?
      render json: { error: error.message }, status: :unprocessable_content
    else
      redirect_to @batch ? contract_wizard_path(@batch) : contracts_path, alert: error.message, status: :see_other
    end
  end

  def connect
    unless ContractArchive::Docusign.enabled?(current_account)
      raise ContractArchive::Invalid, 'DocuSign is not configured.'
    end

    if params[:batch_id].present?
      @batch = owned.find(params[:batch_id])
      unless @batch.source == 'docusign' && @batch.connection.blank? && @batch.failure?
        raise ActiveRecord::RecordNotFound
      end
    else
      @batch = ContractImport.workflow(current_user, 'docusign', fallback)
      ExpireContractWizardJob.perform_in(1.day, @batch.id)
    end
    state = SecureRandom.urlsafe_base64(32)
    session[:contract_oauth] = [@batch.id, Digest::SHA256.hexdigest(state), 10.minutes.from_now.to_i]
    redirect_to ContractArchive::Docusign.new(@batch).authorize(state), allow_other_host: true, status: :see_other
  end

  def callback
    id, digest, expires = session.delete(:contract_oauth)
    unless expires.to_i > Time.current.to_i &&
           ActiveSupport::SecurityUtils.secure_compare(digest.to_s, Digest::SHA256.hexdigest(params[:state].to_s))
      raise ContractArchive::Invalid, 'The connection expired. Start again from Signed contracts.'
    end

    @batch = owned.where(source: 'docusign').find(id)
    raise ActiveRecord::RecordNotFound unless @batch.credentials.key?('verifier')

    accounts = ContractArchive::Docusign.new(@batch).connect(params[:code])
    if @batch.settings['account']
      selected = accounts.find { |a| a['account_id'] == @batch.settings.dig('account', 'account_id') }
      raise ContractArchive::Docusign::Reconnect unless selected

      @batch.update!(settings: @batch.settings.merge('account' => selected))
      ContractArchive::Wizard.new(@batch, @directory).retry!
    else
      @batch.update!(phase: 'choose', failure: nil, settings: { 'accounts' => accounts })
    end
    redirect_to contract_wizard_path(@batch), status: :see_other
  rescue ContractArchive::Docusign::Reconnect, ContractArchive::Docusign::Unavailable,
         ContractArchive::Docusign::Throttled, KeyError, ContractArchive::Invalid
    @batch&.update!(connection: nil, failure: 'Connect DocuSign to continue.')
    redirect_to contracts_path, alert: 'Connection unsuccessful. Reconnect from Signed contracts.', status: :see_other
  end

  def choose
    date = Date.iso8601(params[:from].to_s)
    raise ContractArchive::Invalid, 'Choose a start date through today.' if date > Time.current.utc.to_date

    @batch.with_lock do
      raise ActiveRecord::RecordNotFound unless @batch.phase == 'choose'

      account = @batch.settings.fetch('accounts').find { |a| a['account_id'] == params[:account_id] }
      raise ContractArchive::Invalid, 'Select an account from the list.' unless account

      settings = { 'account' => account, 'from' => date.to_time(:utc).iso8601, 'through' => Time.current.utc.iso8601 }
      @batch.update!(phase: 'scanning', settings:, fallback_subject: fallback, failure: nil)
    end
    @batch.enqueue
    redirect_to contract_wizard_path(@batch), status: :see_other
  rescue Date::Error
    redirect_to contract_wizard_path(@batch), alert: 'Choose a valid start date.', status: :see_other
  end

  def upload
    batch = ContractArchive::Upload.start(current_user, fallback, params[:size].to_i, params[:fingerprint].to_s)
    render json: { offset: batch.received, part: part_contract_wizard_path(batch), status: contract_wizard_path(batch) }
  end

  def part
    raise ActiveRecord::RecordNotFound unless @batch.source == 'upload'

    ContractArchive::Upload.append(@batch, params[:offset].to_i, params[:file])
    render json: { offset: @batch.received }
  end

  def show
    @counts = @batch.counts
    @fallback = @batch.fallback_subject
    if @batch.phase == 'review' && @directory&.members&.key?(@fallback)
      wizard = ContractArchive::Wizard.new(@batch, @directory)
      if @directory.source_name
        @senders = @batch.items.where(result: 'pending').where.not(sender_email: nil).group(:sender_email).count.sort
      end
      @plan = wizard.plan
      @stamp = wizard.stamp(@plan)
    end
    @errors = @batch.items.where(result: 'failed').limit(10)
  rescue ContractArchive::Invalid => e
    if @senders
      flash.now[:alert] = e.message
    else
      redirect_to contracts_path, alert: e.message
    end
  end

  def map_sender
    wizard = ContractArchive::Wizard.new(@batch, @directory)
    wizard.map_sender!(params[:sender], params[:owner], params[:owner_tenant], reset: params[:reset] == '1')
    redirect_to contract_wizard_path(@batch), notice: 'Preview updated. No contracts were imported.', status: :see_other
  end

  def change_fallback
    @batch.with_lock do
      raise ActiveRecord::RecordNotFound unless @batch.phase == 'review'

      @batch.update!(fallback_subject: fallback)
    end
    redirect_to contract_wizard_path(@batch), status: :see_other
  end

  def approve
    ContractArchive::Wizard.new(@batch, @directory).approve!(params[:stamp])
    redirect_to contract_wizard_path(@batch), status: :see_other
  end

  def resume
    ContractArchive::Wizard.new(@batch, @directory).retry!
    redirect_to contract_wizard_path(@batch), status: :see_other
  end

  def destroy
    @batch.with_lock do
      raise ActiveRecord::RecordNotFound if @batch.running? || @batch.confirmed_at?

      @batch.update!(phase: 'discarded', connection: nil, review: {})
    end
    ExpireContractWizardJob.perform_async(@batch.id)
    redirect_to contracts_path, notice: 'Remaining import data discarded. Completed records are unchanged.',
                                status: :see_other
  end

  def report
    plan = if @batch.phase == 'review'
             ContractArchive::Wizard.new(@batch, @directory).plan
           else
             @batch.review
           end
    csv = CSV.generate do |out|
      out << %w[envelope_id subject sender_email result owner_email assignment error owner_organization]
      @batch.items.find_in_batches(batch_size: 500) do |items|
        records = ImportedContract.where(account_id: current_account.id, envelope_id: items.pluck(:envelope_id))
                                  .index_by(&:envelope_id)
        items.each do |item|
          record = records[item.envelope_id]
          row = report_row(item, record, plan[item.sender_email.to_s])
          out << row.map { |value| value.to_s.match?(/\A[[:space:]]*[=+@-]/) ? "'#{value}" : value }
        end
      end
    end
    send_data csv, filename: "contract-import-#{@batch.id}.csv", type: 'text/csv'
  end

  private

  def report_row(item, record, mapping)
    if record
      email = record.owner_email
      reason = record.needs_review? ? 'fallback' : 'assigned'
    else
      email = mapping&.fetch('email')
      reason = mapping&.fetch('reason')
    end
    org = record ? record.owner_org_name : mapping&.fetch('org_name', nil)
    [item.envelope_id, item.details['subject'], item.sender_email, item.result, email, reason, item.error, org]
  end

  def owned
    ContractImport.owned_by(current_user).where.not(source: nil).where.not(phase: %w[expired discarded])
  end

  def load_batch
    @batch = owned.find(params[:id])
  end

  def no_referrer
    # The wizard posts forms back to Sign. Suppressing the same-origin Origin header fails Rails CSRF checks.
    response.headers['Referrer-Policy'] = action_name == 'show' ? 'same-origin' : 'no-referrer'
  end

  def fallback
    subject = params[:fallback]
    raise ContractArchive::Invalid, 'Select an active fallback owner.' unless @directory.members.key?(subject)

    subject
  end
end
