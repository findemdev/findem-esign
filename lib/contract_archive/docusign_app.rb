# frozen_string_literal: true

module ContractArchive
  # Never take an OAuth host or redirect URI from a request. Server configuration takes precedence.
  class DocusignApp
    KEY = 'contract_archive_docusign'
    PRODUCTION = 'https://account.docusign.com'
    SANDBOX = 'https://account-d.docusign.com'

    def self.managed?
      %w[DOCUSIGN_CLIENT_ID DOCUSIGN_CLIENT_SECRET DOCUSIGN_REDIRECT_URI].all? { |key| ENV[key].present? }
    end

    def self.callback
      Rails.application.routes.url_helpers.callback_contract_wizards_url(host: Docuseal::HOST, protocol: 'https')
    end

    def self.configured?(account)
      managed? || account.encrypted_configs.exists?(key: KEY)
    end

    def self.configure!(account, id, secret)
      raise Invalid, 'The server manages this connection.' if managed?
      unless id.is_a?(String) && id.strip.match?(Docusign::ID) &&
             secret.is_a?(String) && secret.strip.match?(/\A[[:graph:]]{1,512}\z/)
        raise Invalid, 'Enter the integration key and secret for a production DocuSign app.'
      end

      config = account.encrypted_configs.find_or_initialize_by(key: KEY)
      config.update!(value: { 'id' => id.strip, 'secret' => secret.strip, 'revision' => SecureRandom.uuid })
    end

    attr_reader :id, :redirect_uri, :auth, :revision

    def initialize(account)
      if self.class.managed?
        @id = ENV.fetch('DOCUSIGN_CLIENT_ID')
        @secret = ENV.fetch('DOCUSIGN_CLIENT_SECRET')
        @redirect_uri = ENV.fetch('DOCUSIGN_REDIRECT_URI')
        @auth = ENV['DOCUSIGN_SANDBOX'] == 'true' ? SANDBOX : PRODUCTION
      else
        config = account.encrypted_configs.find_by(key: KEY)&.value
        raise Docusign::Reconnect unless config

        @id, @secret, @revision = config.values_at('id', 'secret', 'revision')
        @redirect_uri = self.class.callback
        @auth = PRODUCTION
      end
    end

    def authenticate(request)
      request.basic_auth(@id, @secret)
    end

    def inspect
      '#<ContractArchive::DocusignApp [FILTERED]>'
    end
  end
end
