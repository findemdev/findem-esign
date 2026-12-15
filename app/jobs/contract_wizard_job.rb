# frozen_string_literal: true

class ContractWizardJob
  include Sidekiq::Job

  sidekiq_options retry: 2

  def perform(id, generation, watchdog = nil)
    batch = ContractImport.find_by(id:)
    return unless batch && claim(batch, generation, watchdog)

    # A lost worker leaves a recoverable checkpoint, even if it never enqueues the next page.
    self.class.perform_in(10.minutes, id, batch.generation, 'watchdog')
    advance(batch)
  rescue ContractArchive::Docusign::Throttled => e
    retry_later(batch, e.seconds)
  rescue ContractArchive::Docusign::Reconnect
    batch.update!(failure: 'Reconnect the same DocuSign account to continue.', connection: nil)
  rescue ContractArchive::Invalid => e
    batch.update!(failure: e.message.truncate(250))
  rescue StandardError => e
    raise unless batch

    Rails.logger.warn("Contract import #{id} interrupted (#{e.class})")
    attempts = batch.settings.fetch('attempts', 0)
    if attempts >= 3
      batch.update!(failure: 'The import was interrupted. Retry to continue from the last saved envelope.')
    else
      batch.settings = batch.settings.merge('attempts' => attempts + 1)
      retry_later(batch, [10, 60, 300].fetch(attempts))
    end
  end

  private

  def advance(batch)
    actor = batch.account.users.active.find_by(platform_subject: batch.actor_subject)
    unless actor && !batch.account.archived_at? && Ability.new(actor).can?(:manage, ImportedContract)
      return batch.update!(failure: 'The importing administrator no longer has access.', connection: nil)
    end

    if batch.phase == 'scanning'
      ContractArchive::Inventory.new(batch).scan
    else
      ContractArchive::Publisher.new(batch, actor).advance
    end
    batch.update!(settings: batch.settings.except('attempts')) if batch.settings.key?('attempts')
    batch.enqueue if batch.running?
  end

  def claim(batch, generation, watchdog)
    batch.with_lock do
      next false unless batch.running? && batch.generation == generation
      next false if batch.retry_at&.future?

      if watchdog && batch.updated_at > 10.minutes.ago
        self.class.perform_in(10.minutes, batch.id, generation, 'watchdog')
        next false
      end

      batch.update!(generation: generation + 1, retry_at: nil)
    end
  end

  def retry_later(batch, delay)
    batch.update!(retry_at: delay.seconds.from_now)
    batch.enqueue(delay)
  end
end
