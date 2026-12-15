# frozen_string_literal: true

module ContractArchive
  class Import
    INLINE_FILES = 10
    CHANGED = 'The import changed. Review the export again.'
    attr_reader :rows

    def initialize(actor, directory, fallback)
      @actor = actor
      @directory = directory
      @fallback = fallback
      raise Invalid, 'Choose an active workspace member.' unless directory.members.key?(fallback)
    end

    def preview!(upload)
      raise Invalid, 'Choose a ZIP export.' unless upload.is_a?(ActionDispatch::Http::UploadedFile)

      @rows = Export.read(upload.tempfile.path)
      known = existing
      @rows.each do |row|
        attrs = row[:attributes]
        id = attrs[:envelope_id]
        if known.key?(id) && known[id] != attrs[:source_digest]
          raise Invalid, "Envelope #{id} already exists with different contents. Check the original export."
        end

        row.merge!(assignment(attrs[:sender_email])).merge!(duplicate: known.key?(id))
      end
      return if rows.all? { |row| row[:duplicate] }

      stage(upload)
    end

    def confirm!(batch)
      batch.with_lock do
        unless batch.account_id == @actor.account_id && batch.actor_subject == @actor.platform_subject &&
               batch.queued_at.nil? && batch.created_at >= 30.minutes.ago
          raise Invalid, 'This preview has expired.'
        end

        batch.review.each_value do |item|
          raise Invalid, CHANGED unless assignment(item['sender']).stringify_keys == item['assignment']
        end
        batch.update!(queued_at: Time.current)
      end

      if batch.review.values.sum { |item| item['files'] } > INLINE_FILES || batch.archive.byte_size > 10.megabytes
        PublishContractImportJob.perform_async(batch.id)
        nil
      else
        PublishContractImportJob.new.perform(batch.id)
        batch.reload
        raise Invalid, batch.failure if batch.failure?

        batch.imported_contracts.count
      end
    end

    private

    def existing
      ids = rows.map { |row| row[:attributes][:envelope_id] }
      ImportedContract.where(account: @actor.account, envelope_id: ids).pluck(:envelope_id, :source_digest).to_h
    end

    def assignment(sender)
      matched = @directory.match(sender)
      owner = matched || @fallback
      { owner:, email: @directory.members.fetch(owner), reason: matched ? 'matched' : 'unmatched' }
    end

    def stage(upload)
      review = rows.reject { |row| row[:duplicate] }.to_h do |row|
        attrs = row[:attributes]
        [attrs[:envelope_id], { digest: attrs[:source_digest], sender: attrs[:sender_email], files: row[:files].size,
                                assignment: row.slice(:owner, :email, :reason) }]
      end
      upload.rewind
      batch = ContractImport.new(account: @actor.account, actor_subject: @actor.platform_subject,
                                 actor_email: @actor.email, fallback_subject: @fallback, review:)
      batch.archive.attach(io: upload.tempfile, filename: 'export.zip', content_type: 'application/zip',
                           identify: false, metadata: { contract_archive: true, analyzed: true })
      batch.save!
      ExpireContractImportJob.perform_in(31.minutes, batch.id)
      batch
    end
  end
end
