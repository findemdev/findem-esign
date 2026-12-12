# frozen_string_literal: true

# == Schema Information
#
# Table name: users
#
#  id                     :bigint           not null, primary key
#  archived_at            :datetime
#  confirmation_sent_at   :datetime
#  confirmation_token     :string
#  confirmed_at           :datetime
#  consumed_timestep      :integer
#  current_sign_in_at     :datetime
#  current_sign_in_ip     :string
#  email                  :string           not null
#  encrypted_password     :string           not null
#  failed_attempts        :integer          default(0), not null
#  first_name             :string
#  last_name              :string
#  last_sign_in_at        :datetime
#  last_sign_in_ip        :string
#  locked_at              :datetime
#  otp_required_for_login :boolean          default(FALSE), not null
#  otp_secret             :string
#  platform_subject       :string
#  remember_created_at    :datetime
#  reset_password_sent_at :datetime
#  reset_password_token   :string
#  role                   :string           not null
#  sign_in_count          :integer          default(0), not null
#  unconfirmed_email      :string
#  unlock_token           :string
#  uuid                   :string           not null
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#  account_id             :bigint           not null
#
# Indexes
#
#  index_users_on_account_id                       (account_id)
#  index_users_on_account_id_and_email             (account_id,email) UNIQUE
#  index_users_on_account_id_and_platform_subject  (account_id,platform_subject) UNIQUE
#  index_users_on_reset_password_token             (reset_password_token) UNIQUE
#  index_users_on_unbound_email                    (email) UNIQUE WHERE (platform_subject IS NULL)
#  index_users_on_unlock_token                     (unlock_token) UNIQUE
#  index_users_on_uuid                             (uuid) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (account_id => accounts.id)
#
class User < ApplicationRecord
  ROLES = [
    ADMIN_ROLE = 'admin',
    MEMBER_ROLE = 'member'
  ].freeze

  # How long a person in a platform account stays signed in after the platform signs them in (timedout?).
  PLATFORM_TIMEOUT = 8.hours

  EMAIL_REGEXP = /[^@;,<>\s]+@[^@;,<>\s]+/

  FULL_EMAIL_REGEXP =
    /\A[a-z0-9][.']?(?:(?:[a-z0-9_-]+[.+'])*[a-z0-9_-]+)*@(?:[a-z0-9]+[.-])*[a-z0-9]+\.[a-z]{2,}\z/i

  has_one_attached :signature
  has_one_attached :initials

  belongs_to :account
  has_one :access_token, dependent: :destroy
  has_many :access_tokens, dependent: :destroy
  has_many :mcp_tokens, dependent: :destroy
  has_many :templates, dependent: :destroy, foreign_key: :author_id, inverse_of: :author
  has_many :template_folders, dependent: :destroy, foreign_key: :author_id, inverse_of: :author
  has_many :user_configs, dependent: :destroy
  has_many :encrypted_configs, dependent: :destroy, class_name: 'EncryptedUserConfig'
  has_many :email_messages, dependent: :destroy, foreign_key: :author_id, inverse_of: :author

  devise :two_factor_authenticatable, :recoverable, :rememberable, :validatable, :trackable, :lockable, :timeoutable

  attribute :role, :string, default: ADMIN_ROLE
  attribute :uuid, :string, default: -> { SecureRandom.uuid }

  scope :active, -> { where(archived_at: nil) }
  scope :archived, -> { where.not(archived_at: nil) }
  scope :admins, -> { where(role: ADMIN_ROLE) }

  validates :email, format: { with: /\A[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\z/ }
  validates :email, uniqueness: { scope: :account_id }, if: :platform_subject?
  validate :email_kept_in_platform_account, on: :update

  # Password sign-in, reset and unlock have no workspace context. Never select a Studio identity by email.
  def self.find_first_by_auth_conditions(conditions, options = {})
    super(conditions, options.merge(platform_subject: nil))
  end

  # Devise's Validatable uses this hook for its global email uniqueness and format checks. Studio users use
  # the stricter format above and a unique email per account. Password and presence checks still apply.
  def devise_will_save_change_to_email?
    !platform_subject? && super
  end

  def access_token
    super || build_access_token.tap(&:save!)
  end

  # A platform account is API-only: no password-reset or unlock emails, so nobody takes over its user by email.
  def send_devise_notification(...)
    return if account.external_id?

    super
  end

  def active_for_authentication?
    super && !archived_at? && !account.archived_at?
  end

  # A person in a platform account is not remembered, and is signed out PLATFORM_TIMEOUT after they last signed in,
  # however often they visit: they come back through the platform, which checks them and their role again
  # (PlatformSessions). A sign-in's own request has no last visit yet, and its time starts there. Nobody else times out.
  def remember_me
    !account&.external_id?
  end

  def remember_me?(token, generated_at)
    !account&.external_id? && super
  end

  def timedout?(last_access)
    return false unless last_access && account&.external_id?

    current_sign_in_at.nil? || current_sign_in_at <= PLATFORM_TIMEOUT.ago
  end

  # The user a platform account's apps send with (Api::Platform::AccountsController#stand_for_tenant), not a person.
  def stands_for_tenant?
    user_configs.find_by(key: UserConfig::STANDS_FOR_TENANT)&.value == true
  end

  def sidekiq?
    return true if Rails.env.development?

    role == 'admin'
  end

  def self.sign_in_after_reset_password
    if PasswordsController::Current.user.present?
      !PasswordsController::Current.user.otp_required_for_login
    else
      true
    end
  end

  def initials
    [first_name&.first, last_name&.first].compact_blank.join.upcase
  end

  def full_name
    [first_name, last_name].compact_blank.join(' ')
  end

  def friendly_name
    if full_name.present?
      %("#{full_name.delete('"')}" <#{email}>)
    else
      email
    end
  end

  private

  # Only the platform supplies the email for a workspace identity.
  def email_kept_in_platform_account
    errors.add(:email, :invalid) if will_save_change_to_email? && account&.external_id?
  end
end
