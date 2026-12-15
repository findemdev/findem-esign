# frozen_string_literal: true

module ContractArchive
  class Upload
    CHUNK = 8.megabytes
    META = { contract_archive: true, analyzed: true }.freeze

    def self.start(user, fallback, size, fingerprint)
      unless size.between?(1, Export::MAX_ARCHIVE) && fingerprint.match?(/\A[a-f0-9]{64}\z/)
        raise Invalid, 'Choose an export ZIP of up to 20 GB.'
      end

      pending = ContractImport.owned_by(user).where(phase: 'uploading', fallback_subject: fallback)
      settings = { 'size' => size, 'fingerprint' => fingerprint }
      pending.detect { |batch| batch.settings == settings } || begin
        batch = ContractImport.workflow(user, 'upload', fallback)
        batch.update!(phase: 'uploading', settings:)
        ExpireContractWizardJob.perform_in(1.day, batch.id)
        batch
      end
    end

    def self.single(user, fallback, upload)
      raise Invalid, 'Use a ZIP of up to 20 GB.' if upload.size > Export::MAX_ARCHIVE

      batch = ContractImport.workflow(user, 'upload', fallback)
      ExpireContractWizardJob.perform_in(1.day, batch.id)
      batch.archive.attach(io: upload.tempfile, filename: 'export.zip', content_type: 'application/zip',
                           identify: false, metadata: META)
      batch.update!(phase: 'scanning')
      batch.enqueue
      batch
    end

    def self.append(batch, offset, file)
      raise Invalid, 'Missing upload part.' unless file.is_a?(ActionDispatch::Http::UploadedFile)

      batch.with_lock do
        return if batch.received > offset

        remaining = batch.settings.fetch('size') - batch.received
        unless batch.phase == 'uploading' && offset == batch.received && file.size == [CHUNK, remaining].min
          raise Invalid, 'Upload interrupted. Select the same file to continue.'
        end

        ActiveStorage::Attachment.create!(record: batch, name: 'parts', blob: part(file, offset))
        batch.update!(received: offset + file.size, phase: remaining == file.size ? 'scanning' : 'uploading')
      end
      batch.enqueue if batch.phase == 'scanning'
    end

    def self.part(file, offset)
      ActiveStorage::Blob.create_and_upload!(io: file.tempfile, filename: 'part.bin',
                                             content_type: 'application/octet-stream',
                                             identify: false, metadata: META.merge(offset:))
    end

    def self.open(batch)
      return batch.archive.open { |file| yield(file.path) } if batch.archive.attached?

      Tempfile.create(['history', '.zip'], binmode: true) do |file|
        batch.parts_attachments.includes(:blob).find_each do |part|
          raise Invalid, 'The export is incomplete.' unless part.metadata['offset'] == file.pos

          part.download { |bytes| file.write(bytes) }
          batch.touch if batch.updated_at < 1.minute.ago
        end
        file.flush
        raise Invalid, 'The upload is incomplete.' unless file.size == batch.settings['size']

        yield(file.path)
      end
    end
  end
end
