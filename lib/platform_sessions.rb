# frozen_string_literal: true

# The platform's sign-in hand-off (GET /platform/session): a person signed in on the platform that runs this instance
# opens their tenant's account here without a password. The platform signs a single-use, 60-second HS256 token with a
# key derived from PLATFORM_API_TOKEN, which it already holds (that token can already create and re-key every account).
module PlatformSessions
  AUDIENCE = 'findem-sign-session'
  KEY_LABEL = 'findem-sign/session/v1'
  TTL = 60
  NEXT_MAX = 512

  Refused = Class.new(StandardError) do
    attr_reader :status

    def initialize(status)
      @status = status
      super(status.to_s)
    end
  end

  module_function

  def key
    token = Docuseal.platform_api_token.to_s
    ats_token = Docuseal.ats_platform_api_token

    if token.present? && ats_token.present? && ActiveSupport::SecurityUtils.secure_compare(token, ats_token)
      raise Docuseal::InvalidAtsPlatformConfiguration, 'ATS platform configuration is invalid'
    end

    OpenSSL::HMAC.digest('SHA256', token, KEY_LABEL)
  end

  # The token's claims, once: a bad signature, audience or lifetime, an expired or reused token is refused as unauthorized.
  def verify!(token)
    require 'jwt'

    claims, = JWT.decode(token.to_s, key, true, algorithm: 'HS256', aud: AUDIENCE, verify_aud: true,
                                                required_claims: %w[exp iat jti sub tenant email])

    raise Refused, :unauthorized if claims['exp'].to_i - claims['iat'].to_i > TTL
    raise Refused, :unauthorized unless claim_once(claims['jti'].to_s)

    claims
  rescue JWT::DecodeError
    raise Refused, :unauthorized
  end

  def claim_once(jti)
    return false if jti.blank?

    Sidekiq.redis { |conn| conn.call('SET', "platform_session:#{jti}", '1', 'NX', 'EX', TTL * 2) } == 'OK'
  end

  # Studio signs the workspace, person and role together. A person has a separate user in each workspace.
  def user_for!(claims)
    subject = claims['sub']
    tenant = claims['tenant']
    email = claims['email'].to_s.strip.downcase
    raise Refused, :unauthorized unless subject.is_a?(String) && subject.present? && subject == subject.strip
    raise Refused, :unauthorized unless tenant.is_a?(String) && tenant.present? && email.present?

    account = Account.active.find_by(external_id: tenant)

    raise Refused, :not_found unless account

    user = account.users.find_by(platform_subject: subject)
    role = role_for(claims)

    return bind_user(account, subject, email, claims['name'].to_s, role) unless user

    check_user!(user, subject, email)
    user.update_column(:role, role) if user.role != role

    user
  end

  # Serialize first opens only. Re-read under the lock so two tabs cannot create two users or race to claim a
  # pre-existing user. Keeping that user's id preserves their documents, settings and audit history.
  def bind_user(account, subject, email, name, role)
    account.with_lock do
      raise Refused, :not_found if account.archived_at?

      user = account.users.find_by(platform_subject: subject) || account.users.find_by(email:)

      if user
        check_user!(user, subject, email)
        user.update!(platform_subject: subject, role:)
      else
        first_name, last_name = name.strip.split(/\s+/, 2)
        user = account.users.create!(platform_subject: subject, email:, first_name:, last_name:, role:,
                                     password: SecureRandom.base58(32), confirmed_at: Time.current)
      end

      user
    end
  rescue ActiveRecord::RecordInvalid
    raise Refused, :unauthorized
  rescue ActiveRecord::RecordNotUnique
    raise Refused, :conflict
  end

  def check_user!(user, subject, email)
    raise Refused, :forbidden if user.archived_at? || user.stands_for_tenant?
    raise Refused, :conflict if user.email != email || (user.platform_subject? && user.platform_subject != subject)
  end

  # The platform's owners and admins administer the account (`role: "admin"`); anyone else, and a token without a role, is
  # a member, who sees only the documents they sent (Ability).
  def role_for(claims)
    claims['role'] == User::ADMIN_ROLE ? User::ADMIN_ROLE : User::MEMBER_ROLE
  end

  # A path on this site, never another origin or the API; anything else lands on the home page.
  def next_path(value)
    path = value.to_s

    return '/' if path.empty? || path.length > NEXT_MAX || !path.start_with?('/') || path.start_with?('//') ||
                  path.include?('\\') || path.match?(/[[:cntrl:]]/)

    uri = URI.parse(path)
    decoded = URI::DEFAULT_PARSER.unescape(uri.path)

    return '/' if uri.host || uri.scheme || decoded == '/api' || decoded.start_with?('/api/') ||
                  uri.path.match?(/%2f|%5c/i) || decoded.match?(/[[:cntrl:]]/) ||
                  decoded.split('/').intersect?(%w[. ..])

    path
  rescue URI::InvalidURIError, ArgumentError
    '/'
  end
end
