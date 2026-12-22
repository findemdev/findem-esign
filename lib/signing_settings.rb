# frozen_string_literal: true

class SigningSettings
  Invalid = Class.new(StandardError)
  LOGO = 'signing_logo_png'
  DRAFT = 'signing_disclosure_draft'
  REMINDERS = 'signing_reminder_days'
  ORDER = AccountConfig::ENFORCE_SIGNING_ORDER_KEY
  DELEGATE = AccountConfig::ALLOW_TO_DELEGATE_KEY
  CONSENT = AccountConfig::SIGNING_CONSENT_KEY

  def self.ordered?(account)
    account.external_id? && account.account_configs.exists?(key: ORDER, value: true)
  end

  def self.studio_english?(account, locale = I18n.locale)
    account.external_id? && locale.to_s.split('-').first == 'en'
  end

  # Match the invitation groups. View-only recipients never hold up a signer.
  def self.invitation_steps(roles, viewers)
    steps = roles.each_with_index.filter_map do |role, index|
      [role['uuid'], role['order'] || index] unless viewers.include?(role['uuid'])
    end.to_h
    positions = steps.values.uniq.sort.each_with_index.to_h

    steps.transform_values { |order| positions.fetch(order) + 1 }
  end

  # In a platform account an API request must ask for delegation, signer by signer: the platform's apps send documents
  # that only the named person may sign.
  def self.delegatable?(submitter)
    submission = submitter.submission

    return true if !submission.account.external_id? || submission.source.in?(%w[invite bulk])

    submission.source == 'api' && submitter.preferences['allow_to_delegate'] == true
  end

  def initialize(account)
    @configs = account.account_configs
  end

  def value(key)
    @configs.find_by(key:)&.value
  end

  def save_rules!(order:, delegate:, reminders:, first:, second:)
    days = [first, second].compact_blank.map { |day| Integer(day, exception: false) } if reminders
    if reminders && (days.empty? || days.any? { |n| !n&.between?(1, 30) } || days != days.uniq.sort)
      raise Invalid, 'Choose one or two increasing reminder days between 1 and 30.'
    end

    save(ORDER, order)
    save(DELEGATE, delegate)
    return if value(REMINDERS)&.fetch('days', nil) == days

    save(REMINDERS, days && { 'days' => days, 'generation' => SecureRandom.uuid })
  end

  def save_logo!(upload)
    unless upload.is_a?(ActionDispatch::Http::UploadedFile) && upload.size.between?(1, 2.megabytes) &&
           upload.content_type.in?(%w[image/png image/jpeg])
      raise Invalid, 'Choose a PNG or JPEG under 2 MB.'
    end

    bytes = upload.read
    unless Marcel::MimeType.for(StringIO.new(bytes)) == upload.content_type
      raise Invalid, 'Choose a valid PNG or JPEG file.'
    end

    image = ImageUtils.load_vips(bytes, content_type: upload.content_type)
    raise Invalid, 'Choose a logo up to 4096 × 4096 pixels.' if [image.width, image.height].max > 4096

    # Keep a small, static, metadata-free PNG. Never serve the original file or an external URL.
    png = image.autorot.thumbnail_image(360, height: 112, size: :down).pngsave_buffer(strip: true)
    save(LOGO, Base64.strict_encode64(png))
  rescue Vips::Error, ImageUtils::UnsupportedFormat
    raise Invalid, 'Could not read this image. Choose another PNG or JPEG.'
  end

  def save_draft!(version, text)
    unless version.is_a?(String) && version.match?(Params::PlatformAccountValidator::CONSENT_VERSION_REGEXP) &&
           text.is_a?(String) && text.present? && text.size <= Params::PlatformAccountValidator::CONSENT_TEXT_MAX_LENGTH
      raise Invalid, 'Provide a valid version and up to 20,000 characters of disclosure text.'
    end

    text = text.gsub(/\r\n?/, "\n")
    if value(CONSENT)&.dig('version') == version && value(CONSENT)['text'] != text
      raise Invalid, 'Use a new version when changing the active wording.'
    end

    save(DRAFT, { 'version' => version, 'text' => text })
  end

  def disclosure_stamp(active = value(CONSENT), draft = value(DRAFT))
    Digest::SHA256.hexdigest([active&.values_at('version', 'text'), draft&.values_at('version', 'text')].to_json)
  end

  def change_disclosure!(operation, stamp, confirmed)
    unless confirmed && stamp == disclosure_stamp
      raise Invalid, 'Review and confirm the current wording before changing the disclosure.'
    end

    case operation
    when 'publish'
      draft = value(DRAFT)
      raise Invalid, 'Save a draft first.' unless draft

      save_draft!(draft['version'], draft['text'])
      save(CONSENT, draft)
      remove(DRAFT)
    when 'disable'
      save(DRAFT, value(CONSENT)) unless value(DRAFT)
      remove(CONSENT)
    else
      raise Invalid, 'Choose a disclosure action.'
    end
  end

  def remove(key)
    @configs.where(key:).destroy_all
  end

  private

  def save(key, value)
    return remove(key) if value.nil?

    @configs.find_or_initialize_by(key:).update!(value:)
  end
end
