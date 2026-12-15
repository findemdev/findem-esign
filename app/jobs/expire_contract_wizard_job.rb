# frozen_string_literal: true

class ExpireContractWizardJob
  include Sidekiq::Job

  def perform(id)
    batch = ContractImport.where.not(source: nil).find_by(id:)
    return unless batch

    expired = batch.with_lock do
      next false if batch.phase != 'discarded' && (batch.running? || batch.updated_at > 1.day.ago)

      batch.update!(connection: nil, phase: batch.confirmed_at? ? 'done' : 'expired', review: {})
    end
    return self.class.perform_in(1.hour, id) unless expired

    batch.archive.purge_later if batch.archive.attached?
    batch.parts.purge_later if batch.parts.attached?
    return if batch.confirmed_at?

    batch.items.where.not(result: 'imported').find_each(&:destroy!)
  end
end
