# frozen_string_literal: true

module ContractArchive
  # Bind the confirmation to the administrator, workspace, reviewed owner and exact versions of all selected rows.
  class Transfer
    STALE = 'The selection changed or expired. Review the owners again.'

    def initialize(actor, directory)
      @actor = actor
      @directory = directory
      @verifier = Rails.application.message_verifier(:contract_transfer)
      @purpose = "#{actor.account_id}:#{actor.id}:#{actor.platform_subject}"
    end

    def preview(subject, values, tenant = nil)
      target = @directory.owner!(subject, tenant)

      selection = Array(values).to_h { |value| value.to_s.split(':', 2).values_at(0, 1) }
      raise Invalid, 'Select contracts to reassign.' unless selection.size.between?(1, 500)

      rows = records(selection)
      proof = @verifier.generate([target, selection], expires_in: 10.minutes, purpose: @purpose)
      [target.fetch('email'), rows, proof]
    end

    # A compact proof binds the review to the full set across pages. It cannot include a
    # contract that arrived, changed owners or left the fallback queue after the preview.
    def preview_sender(subject, sender, tenant = nil)
      target = @directory.owner!(subject, tenant)
      raise Invalid, 'Choose an unmatched sender.' unless sender.is_a?(String) && sender.present?

      scope = unmatched(sender)
      versions = scope.pluck(:id, :updated_at)
      raise Invalid, STALE if versions.empty?

      values = [target, nil, sender, stamp(versions)]
      proof = @verifier.generate(values, expires_in: 10.minutes, purpose: @purpose)
      [target.fetch('email'), scope.limit(10).to_a, proof, versions.length]
    end

    def confirm(proof)
      target, selection, sender, digest = @verifier.verified(proof, purpose: @purpose)
      raise Invalid, STALE unless target.is_a?(Hash) && @directory.owner!(target['owner'], target['tenant']) == target

      subject, email, tenant, org_name = target.values_at('owner', 'email', 'tenant', 'org_name')

      return transfer_sender(target, sender, digest) if sender

      ImportedContract.transaction do
        records(selection, lock: true).each do |record|
          record.assign_owner!(@actor, subject, email, 'reassigned', tenant:, org_name:)
        end
      end
      [selection.size, email]
    end

    private

    def unmatched(sender)
      ImportedContract.where(account_id: @actor.account_id, sender_email: sender, needs_review: true).order(:id)
    end

    def stamp(versions)
      Digest::SHA256.hexdigest(versions.map { |id, time| [id, time.utc.iso8601(6)] }.to_json)
    end

    def transfer_sender(target, sender, digest)
      subject, email, tenant, org_name = target.values_at('owner', 'email', 'tenant', 'org_name')
      ImportedContract.transaction do
        versions = unmatched(sender).lock.pluck(:id, :updated_at)
        raise Invalid, STALE unless stamp(versions) == digest

        owner = { owner_subject: subject, owner_email: email, owner_tenant: tenant, owner_org_name: org_name }
        history = owner.merge(actor_subject: @actor.platform_subject, actor_email: @actor.email, reason: 'reassigned')
        versions.pluck(0).each_slice(500) do |ids|
          scope = ImportedContract.where(account_id: @actor.account_id, id: ids)
          scope.update_all(owner.merge(needs_review: false, updated_at: Time.current))
          ContractAssignment.insert_all!(ids.map { |id| history.merge(imported_contract_id: id) })
        end
        [versions.length, email]
      end
    end

    def records(selection, lock: false)
      scope = ImportedContract.where(account_id: @actor.account_id, id: selection.keys).order(:id)
      rows = scope.lock(lock).to_a
      raise Invalid, STALE unless rows.size == selection.size &&
                                  rows.all? { |row| selection[row.id.to_s] == row.updated_at.iso8601(6) }

      rows
    end
  end
end
