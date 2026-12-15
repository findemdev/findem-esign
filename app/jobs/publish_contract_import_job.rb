# frozen_string_literal: true

# Only a batch ID crosses the queue. Original files and the approved assignments stay in private storage.
class PublishContractImportJob
  include Sidekiq::Job

  sidekiq_options retry: 2

  sidekiq_retries_exhausted do |job|
    ContractImport.where(id: job['args'].first, confirmed_at: nil)
                  .update_all(failure: 'Storage unavailable. Retry the export.', updated_at: Time.current)
  end

  def perform(id)
    batch = ContractImport.find_by(id:)
    return unless batch&.queued_at? && !batch.confirmed_at? && !batch.failure?

    actor = batch.account.users.active.find_by(platform_subject: batch.actor_subject)
    unless actor && !batch.account.archived_at? && Ability.new(actor).can?(:manage, ImportedContract)
      raise ContractArchive::Invalid, 'Workspace administrator required.'
    end

    rows = batch.archive.open { |file| ContractArchive::Export.read(file.path) }
    fresh = rows.select { |row| batch.review.key?(row[:attributes][:envelope_id]) }
    raise ContractArchive::Invalid, ContractArchive::Import::CHANGED unless fresh.size == batch.review.size

    publish(batch, actor, fresh)
    batch.archive.purge_later
  rescue ActiveRecord::RecordNotUnique, ContractArchive::Invalid => e
    message = e.is_a?(ContractArchive::Invalid) ? e.message : ContractArchive::Import::CHANGED
    batch.with_lock { batch.update!(failure: message) unless batch.confirmed_at? }
  end

  private

  # No database lock during storage I/O. The batch lock and workspace/envelope constraint make retries atomic.
  def publish(batch, actor, rows)
    blobs = []
    rows.each do |row|
      attrs = row[:attributes]
      item = batch.review.fetch(attrs[:envelope_id])
      raise ContractArchive::Invalid, ContractArchive::Import::CHANGED unless item['digest'] == attrs[:source_digest]

      row[:files].each do |file|
        file[:blob] = ContractArchive.save_original(file)
        blobs << file[:blob]
      end
    end
    batch.with_lock do
      raise ContractArchive::Invalid, 'Import already processed.' if batch.confirmed_at? || batch.failure?

      rows.each do |row|
        owner = batch.review.fetch(row[:attributes][:envelope_id]).fetch('assignment')
        contract = batch.imported_contracts.build(row[:attributes].merge(account_id: batch.account_id))
        contract.originals = row[:files].pluck(:blob)
        contract.assign_owner!(actor, owner['owner'], owner['email'], owner['reason'])
      end
      batch.update!(confirmed_at: Time.current, review: {})
    end
  rescue StandardError
    blobs.each(&:purge_later)
    raise
  end
end
