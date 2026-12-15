# frozen_string_literal: true

module ContractArchive
  # Directory membership is resolved at review and rechecked at the human decision. Never assign
  # directly from a submitted email, a recipient's identity, or the account used to connect.
  class Wizard
    def initialize(batch, directory)
      @batch = batch
      @directory = directory
    end

    def plan
      raise Invalid, 'Refresh the Studio member list.' unless @directory
      raise Invalid, 'Choose another fallback owner.' unless @directory.members.key?(@batch.fallback_subject)

      totals = @batch.items.where(result: 'pending').group(:sender_email).count
      totals.sort_by { |sender, _| sender.to_s }.to_h do |sender, count|
        match = @directory.match(sender)
        owner = match || @batch.fallback_subject
        [sender.to_s, { 'owner' => owner, 'email' => @directory.members.fetch(owner), 'count' => count,
                        'reason' => match ? 'matched' : 'unmatched' }]
      end
    end

    def stamp(assignments)
      Digest::SHA256.hexdigest([@batch.id, @batch.generation, @batch.fallback_subject, assignments].to_json)
    end

    def approve!(stamp)
      @batch.with_lock do
        raise Invalid, 'This import is no longer awaiting review.' unless @batch.phase == 'review'

        assignments = plan
        raise Invalid, 'Owners changed. Review the list again.' unless self.stamp(assignments) == stamp

        @batch.update!(phase: 'publishing', queued_at: Time.current, review: assignments)
      end
      @batch.enqueue
    end

    def retry!
      @batch.with_lock do
        raise Invalid, 'This import is not paused.' unless @batch.failure?

        if @batch.phase == 'publishing'
          @batch.items.where(result: 'failed').update_all(result: 'pending', error: nil, updated_at: Time.current)
          if owners_changed?
            @batch.update!(phase: 'review', failure: nil, review: {}, generation: @batch.generation + 1)
            return
          end
        end
        @batch.update!(failure: nil, retry_at: nil, generation: @batch.generation + 1,
                       settings: @batch.settings.except('attempts'))
      end
      @batch.enqueue
    end

    private

    def owners_changed?
      return true unless @directory&.members&.key?(@batch.fallback_subject)

      plan.any? do |sender, mapping|
        previous = @batch.review.fetch(sender)
        previous.slice('owner', 'email', 'reason') != mapping.slice('owner', 'email', 'reason')
      end
    end
  end
end
