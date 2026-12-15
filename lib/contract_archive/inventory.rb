# frozen_string_literal: true

module ContractArchive
  class Inventory
    def initialize(batch)
      @batch = batch
    end

    def scan
      if @batch.source == 'upload'
        scan_export
      else
        fetch_page
      end
    end

    private

    def scan_export
      seen = @batch.items.pluck(:envelope_id, :id).to_h
      known = ImportedContract.where(account_id: @batch.account_id).pluck(:envelope_id, :source_digest).to_h
      Upload.open(@batch) do |path|
        Export.each_envelope(path) do |row, total|
          attrs = row.fetch(:attributes)
          id = attrs[:envelope_id]
          next if seen.key?(id)

          if known.key?(id) && known[id] != attrs[:source_digest]
            raise Invalid, "Envelope #{id} already exists with different contents."
          end

          add_export_item(row, known.key?(id))
          if @batch.cursor.zero? || ((@batch.cursor + 1) % 50).zero?
            @batch.update!(settings: @batch.settings.merge('total' => total), cursor: @batch.cursor + 1)
          else
            @batch.cursor += 1
          end
        end
      end
      @batch.update!(phase: 'review', cursor: @batch.items.count)
      @batch.archive.purge_later if @batch.archive.attached?
      @batch.parts.purge_later if @batch.parts.attached?
    end

    def add_export_item(row, duplicate)
      attrs = row[:attributes]
      item = ContractImportItem.new(contract_import: @batch, envelope_id: attrs[:envelope_id],
                                    sender_email: attrs[:sender_email],
                                    details: attrs.merge(completed_at: attrs[:completed_at].iso8601(6)),
                                    result: duplicate ? 'duplicate' : 'pending')
      blobs = []
      unless duplicate
        row[:files].each { |file| blobs << ContractArchive.save_original(file) }
        item.originals = blobs
      end
      item.save!
    rescue StandardError
      blobs&.each(&:purge_later)
      raise
    end

    def fetch_page
      rows, more, total = Docusign.new(@batch).inventory
      entries = rows.select { |row| row['status'] == 'completed' }.map { |row| envelope(row) }
      known = ImportedContract.where(account_id: @batch.account_id, envelope_id: entries.pluck(:envelope_id))
                              .pluck(:envelope_id).to_set
      entries.each { |item| item[:result] = known.include?(item[:envelope_id]) ? 'duplicate' : 'pending' }
      previous = @batch.cursor
      @batch.with_lock do
        return unless @batch.phase == 'scanning' && @batch.cursor == previous

        @batch.items.insert_all(entries) if entries.any?
        cursor = previous + rows.size
        @batch.update!(cursor:, phase: more ? 'scanning' : 'review', settings: @batch.settings.merge('total' => total))
      end
    end

    def envelope(row)
      id = row.fetch('envelopeId').downcase
      raise Invalid, 'Unexpected DocuSign envelope ID.' unless id.match?(Docusign::ID)

      signers = Array(row.dig('recipients', 'signers')).map do |signer|
        signer.values_at('name', 'email', 'signedDateTime').compact_blank.join(' ')
      end
      sender = row.dig('sender', 'email')&.strip&.downcase.presence
      details = { subject: row['emailSubject'].presence || id, sender_email: sender,
                  completed_at: Time.iso8601(row.fetch('completedDateTime')).utc.iso8601(6),
                  signers: signers.join("\n").presence }
      { envelope_id: id, sender_email: sender, details: }
    rescue ArgumentError, KeyError
      raise Invalid, 'DocuSign did not supply the envelope ID or completion date.'
    end
  end
end
