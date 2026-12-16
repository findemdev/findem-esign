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
        [sender.to_s, resolve_owner(sender).merge('count' => count)]
      end
    end

    def map_sender!(sender, subject, tenant, reset: false)
      @batch.with_lock do
        raise Invalid, 'This review is closed.' unless @batch.phase == 'review'
        raise Invalid, 'Refresh your Sign super admin access.' unless @directory&.source_name
        unless sender.is_a?(String) && sender.present? && @batch.items.exists?(result: 'pending', sender_email: sender)
          raise Invalid, 'Choose a sender in this preview.'
        end

        overrides = @batch.settings.fetch('sender_owners', {}).dup
        if reset
          overrides.delete(sender)
        else
          overrides[sender] = @directory.owner!(subject, tenant)
        end
        @batch.update!(settings: @batch.settings.merge('sender_owners' => overrides))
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

    def resolve_owner(sender)
      target = @batch.settings.dig('sender_owners', sender.to_s)
      if target
        unless @directory.source_name && @directory.owner!(target['owner'], target['tenant']) == target
          raise Invalid, 'An assignment changed. Review the sender again.'
        end

        return target.merge('reason' => 'manual')
      end

      match = @directory.match(sender)
      @directory.owner!(match || @batch.fallback_subject).merge('reason' => match ? 'matched' : 'unmatched')
    end

    def owners_changed?
      return true unless @directory&.members&.key?(@batch.fallback_subject)

      plan.any? do |sender, mapping|
        previous = @batch.review.fetch(sender)
        previous.except('count') != mapping.except('count')
      end
    end
  end
end
