# frozen_string_literal: true

require 'csv'
require 'zip'

module ContractArchive
  # Never extract paths to disk. A file must belong to exactly one envelope, including the
  # certificate. Never render, merge, re-sign or otherwise rewrite the original PDF bytes.
  class Export
    MAX_BYTES = 100.megabytes
    MAX_ARCHIVE = 20.gigabytes
    MAX_ENTRIES = 200_000
    MAX_ENVELOPES = 50_000
    MAX_INDEX = 32.megabytes
    HEADERS = %w[envelope_id subject status sender_email completed_at signers document certificate].freeze
    ALIASES = { 'envelope_subject' => 'subject', 'envelope_status' => 'status', 'email_subject' => 'subject',
                'envelope_sender_email' => 'sender_email', 'completed_date' => 'completed_at',
                'completed_date_time' => 'completed_at', 'document_path' => 'document',
                'certificate_path' => 'certificate', 'envelope_completed_date' => 'completed_at',
                'sender_email_address' => 'sender_email', 'recipient_email' => 'signer_email',
                'recipient_name' => 'signer_name', 'signed_date' => 'signed_at' }.freeze
    CERTIFICATE = /\A(?:summary|certificate(?:[ _-]?of[ _-]?completion)?)\.pdf\z/i

    def self.read(path)
      raise Invalid, 'Use a ZIP of up to 100 MB for immediate preview.' if File.size(path) > MAX_BYTES

      Zip::File.open(path) { |zip| new(zip).envelopes }
    rescue Zip::Error, Zlib::Error, EOFError, Errno::EINVAL
      raise Invalid, 'Use a valid ZIP without encryption.'
    end

    def self.background?(path)
      return true if File.size(path) > 8.megabytes

      Zip::File.open(path) { |zip| zip.size > 1000 || zip.sum(&:size) > 100.megabytes }
    rescue Zip::Error, Zlib::Error, EOFError, Errno::EINVAL
      raise Invalid, 'Use a valid ZIP without encryption.'
    end

    def self.each_envelope(path, &)
      raise Invalid, 'The export is larger than 20 GB.' if File.size(path) > MAX_ARCHIVE

      Zip::File.open(path) { |zip| new(zip, limit: MAX_ARCHIVE).envelopes(&) }
    rescue Zip::Error, Zlib::Error, EOFError, Errno::EINVAL
      raise Invalid, 'Use a valid ZIP without encryption.'
    end

    def self.downloaded_files(path)
      Zip::File.open(path) { |zip| new(zip).downloaded_files }
    rescue Zip::Error, Zlib::Error, EOFError, Errno::EINVAL
      raise Invalid, 'The original file archive is invalid.'
    end

    def downloaded_files
      names = @files.keys
      certificates = names.select { |path| File.basename(path).match?(CERTIFICATE) }
      pdfs(names - certificates, certificates, 'the downloaded envelope')
    end

    def initialize(zip, limit: MAX_BYTES)
      @files = {}
      @remaining = limit
      raise Invalid, 'The ZIP has too many files.' if zip.size > MAX_ENTRIES

      zip.each do |entry|
        next if entry.directory? || entry.name.start_with?('__MACOSX/') || File.basename(entry.name) == '.DS_Store'

        name = entry.name.dup.force_encoding('UTF-8')
        unless name.valid_encoding? && name.length <= 512 && !name.match?(/[[:cntrl:]\\]/) &&
               name.split('/').none? { |part| ['', '.', '..'].include?(part) } && !entry.symlink? && !entry.encrypted?
          raise Invalid, 'Use relative paths and unencrypted files without links.'
        end
        raise Invalid, 'Duplicate file path in ZIP.' if @files.key?(name)

        @files[name] = entry
      end
    end

    def envelopes
      groups = index.group_by { |row| row['envelope_id'].to_s.downcase }
      raise Invalid, 'Include between 1 and 50,000 completed envelopes.' unless groups.size.between?(1, MAX_ENVELOPES)

      @folders = @files.keys.group_by { |path| path.partition('/').first }
      records = []
      groups.each do |id, group|
        row = envelope(id, group)
        block_given? ? yield(row, groups.size) : records << row
      end
      raise Invalid, "Unexpected or unclaimed file: #{@files.keys.first}" if @files.any?

      records
    end

    private

    def read_entry(name, limit: MAX_BYTES)
      entry = @files.delete(name)
      raise Invalid, "Missing or reused file: #{name}" unless entry

      max = [@remaining, limit].min
      message = 'An envelope exceeds 100 MB, the index exceeds 32 MB or the expanded ZIP exceeds 20 GB.'
      raise Invalid, message if entry.size > max

      bytes = entry.get_input_stream { |stream| stream.read(entry.size + 1) }.to_s.b
      raise Invalid, message if bytes.bytesize > max
      raise Invalid, "Corrupt file: #{name}" unless bytes.bytesize == entry.size && Zlib.crc32(bytes) == entry.crc

      @remaining -= bytes.bytesize
      bytes
    end

    def index
      csv = read_entry('index.csv', limit: MAX_INDEX).force_encoding('UTF-8')
      raise Invalid, 'Save index.csv as UTF-8.' unless csv.valid_encoding? && csv.exclude?("\0")

      convert = lambda do |name|
        key = name.to_s.strip.downcase.gsub(/[^a-z0-9]+/, '_')
        ALIASES.fetch(key, key)
      end
      table = CSV.new(csv.delete_prefix("\uFEFF"), headers: true, skip_blanks: true, header_converters: convert)
      table.each_with_index.map do |row, index|
        missing = HEADERS.take(5) - row.headers
        raise Invalid, "Missing columns: #{missing.join(', ')}" if missing.any?
        if row.headers.uniq != row.headers || row.headers.any?(&:blank?)
          raise Invalid, 'Check for duplicate or missing headers.'
        end
        raise Invalid, 'Use up to 150,000 rows per index.' if index >= 150_000

        row.to_h.transform_values { |value| value.to_s.strip }
      end
    rescue CSV::MalformedCSVError
      raise Invalid, 'Check the quoting and delimiters in index.csv.'
    end

    def envelope(id, group)
      raise Invalid, 'Every row needs an envelope ID.' unless id.match?(/\A[a-z0-9_-]{1,120}\z/)

      fields = group.map { |row| row.slice(*HEADERS.take(5)) }.uniq
      raise Invalid, "Conflicting details for #{id}." unless fields.one?

      row = fields.first
      raise Invalid, "Only completed envelopes can be imported (#{id})." unless row['status'].casecmp?('completed')
      unless row['subject'].length.between?(1, 255) && row['sender_email'].length <= 255
        raise Invalid, "Check subject and sender for #{id}."
      end

      attributes = { envelope_id: id, subject: row['subject'], sender_email: row['sender_email'].downcase.presence,
                     completed_at: completed_at(row['completed_at'], id), signers: signers(group) }
      files = originals(group, id)
      hashes = files.map { |file| file.slice(:name, :certificate, :sha256) }
      digest = Digest::SHA256.hexdigest([attributes.merge(completed_at: attributes[:completed_at].iso8601(6)),
                                         hashes].to_json)
      { attributes: attributes.merge(source_digest: digest), files: }
    end

    def completed_at(value, id)
      raise ArgumentError unless value.match?(/(?:Z|[+-]\d\d:\d\d)\z/)

      # Time accepts impossible dates by rolling them into the next month. Historical timestamps must be exact.
      Date.iso8601(value[0, 10])
      Time.zone.rfc3339(value).utc
    rescue ArgumentError
      raise Invalid, "Use an ISO 8601 completion date with time and zone for #{id}."
    end

    def signers(group)
      group.filter_map do |row|
        row['signers'].presence || [row['signer_name'], row['signer_email'], row['signed_at']].compact_blank
                                                                                              .join(' ').presence
      end.uniq.sort.join("\n").presence
    end

    def originals(group, id)
      names = group.pluck('document').compact_blank.uniq
      certificates = group.pluck('certificate').compact_blank.uniq
      if names.empty?
        names = @folders.fetch(group.first['envelope_id'], [])
        certificates = names.select { |path| File.basename(path).match?(CERTIFICATE) } if certificates.empty?
        names -= certificates
      end
      pdfs(names, certificates, id)
    end

    def pdfs(names, certificates, id)
      if names.empty? || !certificates.one?
        raise Invalid, "Include signed PDFs and one completion certificate for #{id}."
      end

      remaining = MAX_BYTES
      (names.sort + certificates).map do |path|
        bytes = read_entry(path, limit: remaining)
        remaining -= bytes.bytesize
        check_pdf(path, bytes)
        { name: File.basename(path), certificate: certificates.include?(path), bytes:,
          sha256: Digest::SHA256.hexdigest(bytes) }
      end
    end

    def check_pdf(path, bytes)
      unless path.downcase.end_with?('.pdf') && bytes.start_with?('%PDF-') && File.basename(path).length <= 255
        raise Invalid, "Expected a PDF: #{path}"
      end

      doc = Pdfium::Document.open_bytes(bytes)
      raise Invalid, "Empty PDF: #{path}" if doc.page_count.zero?
    rescue Pdfium::PdfiumError
      raise Invalid, "Unreadable or password-protected PDF: #{path}"
    ensure
      doc&.close
    end
  end
end
