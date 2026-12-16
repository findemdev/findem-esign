# frozen_string_literal: true

module ContractArchive
  class Publisher
    PAGE = 20

    def initialize(batch, actor)
      @batch = batch
      @actor = actor
      @client = Docusign.new(batch) if batch.source == 'docusign'
    end

    # A receipt and its envelope commit together. A restarted worker only sees the unfinished ones.
    def advance
      @batch.items.where(result: 'pending').order(:id).limit(PAGE).each do |item|
        publish(item)
        @batch.touch if @batch.updated_at < 1.minute.ago
      rescue Invalid => e
        item.update!(result: 'failed', error: e.message.truncate(250))
      rescue ActiveRecord::RecordNotUnique
        item.update!(result: 'failed', error: 'Another import claimed this envelope. Check the signed contract.')
      end
      return if @batch.items.exists?(result: 'pending')

      if @batch.items.exists?(result: 'failed')
        @batch.update!(failure: 'Some envelopes could not be imported. Review the errors and retry those envelopes.')
      else
        @batch.update!(phase: 'done', confirmed_at: Time.current, connection: nil, review: {})
      end
    end

    private

    def publish(item)
      attrs = item.attributes_for_contract
      owner = @batch.review.fetch(item.sender_email.to_s)
      downloads = []
      if @client
        files = @client.documents(item.envelope_id)
        attrs[:source_digest] = Digest::SHA256.hexdigest([attrs, files.pluck(:sha256)].to_json)
        files.each { |file| downloads << ContractArchive.save_original(file) }
      end
      blobs = @client ? downloads : item.originals.blobs.to_a
      certified = blobs.one? { |blob| blob.metadata['certificate'] }
      raise Invalid, 'The signed files are incomplete.' if blobs.size < 2 || !certified

      save!(item, attrs, owner, blobs)
    rescue StandardError
      downloads&.each(&:purge_later)
      raise
    end

    def save!(item, attrs, owner, blobs)
      item.with_lock do
        raise Invalid, 'This envelope was already processed.' if item.result != 'pending'

        record = ImportedContract.new(attrs.merge(contract_import: @batch, account_id: @batch.account_id))
        record.originals = blobs
        record.assign_owner!(@actor, owner.fetch('owner'), owner.fetch('email'), owner.fetch('reason'),
                             tenant: owner['tenant'], org_name: owner['org_name'])
        item.originals.detach unless @client
        item.update!(result: 'imported')
      end
    end
  end
end
