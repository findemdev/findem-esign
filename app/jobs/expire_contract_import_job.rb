# frozen_string_literal: true

class ExpireContractImportJob
  include Sidekiq::Job

  def perform(id)
    batch = ContractImport.find_by(id:)
    return unless batch

    batch.with_lock do
      if batch.confirmed_at? || batch.failure?
        batch.archive.purge_later if batch.archive.attached?
      elsif batch.queued_at? && batch.queued_at > 1.hour.ago
        self.class.perform_in(1.hour, batch.id)
      elsif batch.queued_at?
        batch.update!(failure: 'Import timed out. Retry the export.')
        batch.archive.purge_later
      else
        batch.destroy!
      end
    end
  end
end
