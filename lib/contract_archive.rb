# frozen_string_literal: true

module ContractArchive
  Invalid = Class.new(StandardError)

  def self.save_original(file)
    metadata = { contract_archive: true, analyzed: true, sha256: file[:sha256], certificate: file[:certificate] }
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new(file.delete(:bytes)), filename: file[:name],
                                           content_type: 'application/pdf', identify: false, metadata:)
  end
end
