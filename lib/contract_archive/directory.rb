# frozen_string_literal: true

module ContractArchive
  # Sent server-to-server only on an administrator's Studio hand-off to Contracts. The directory
  # expires separately from sign-in. A missing directory must never silently match everyone to the importer.
  class Directory
    TTL = 15.minutes.to_i
    PREFIX = "findem-sign/directory/v1\n"

    def self.key(jti)
      "sign:contract_directory:#{jti}"
    end

    def self.store(body, signature)
      secret = Docuseal.platform_api_token
      return false if secret.blank? || body.bytesize > 2.megabytes

      PlatformSessions.key # Reject a platform key shared with the ATS provisioning namespace.
      expected = OpenSSL::HMAC.hexdigest('SHA256', secret, PREFIX + body)
      return false unless ActiveSupport::SecurityUtils.secure_compare(expected, signature.to_s)

      data = JSON.parse(body)
      return false unless data['jti'].to_s.match?(/\A[\w-]{32}\z/) && data['members'].is_a?(Array)
      return false unless (Time.current.to_i - data['iat'].to_i).abs <= PlatformSessions::TTL

      Sidekiq.redis { |conn| conn.call('SET', key(data['jti']), body, 'NX', 'EX', TTL) } == 'OK'
    rescue JSON::ParserError, Docuseal::InvalidAtsPlatformConfiguration
      false
    end

    def self.for(user, jti)
      return if jti.blank?

      raw = Sidekiq.redis { |conn| conn.call('GET', key(jti)) }
      return if raw.blank?

      data = JSON.parse(raw)
      return unless data['tenant'] == user.account.external_id && data['sub'] == user.platform_subject

      directory = new(data.fetch('members'))
      directory if directory.members[user.platform_subject] == user.email.downcase
    end

    attr_reader :members, :primary_owner

    def initialize(rows)
      @members = rows.to_h { |row| [row.fetch('sub'), row.fetch('email').strip.downcase] }
      owners = rows.select { |row| row['primary_owner'] == true }
      @primary_owner = owners.first.fetch('sub') if owners.one?
      @subjects = members.keys.group_by { |sub| members.fetch(sub) }
    end

    def match(email)
      subjects = @subjects[email.to_s.strip.downcase]
      subjects.first if subjects&.one?
    end

    def options
      members.map { |sub, email| [@subjects[email].one? ? email : "#{email} (#{sub})", sub] }.sort
    end
  end
end
