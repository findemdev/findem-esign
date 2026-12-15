# frozen_string_literal: true

require 'net/http'

module ContractArchive
  # Only the OAuth exchanges are POSTs. Account and envelope requests always read from the
  # fixed OAuth service or the regional API origin returned by that service. Never follow redirects.
  class Docusign
    Reconnect = Class.new(StandardError)
    Unavailable = Class.new(StandardError)
    Throttled = Class.new(StandardError) do
      attr_reader :seconds

      def initialize(seconds)
        @seconds = seconds
        super('Waiting for the provider’s API limit to reset.')
      end
    end

    ID = /\A[a-zA-Z0-9_-]{1,120}\z/
    PAGE = 100

    def self.enabled?
      %w[DOCUSIGN_CLIENT_ID DOCUSIGN_CLIENT_SECRET DOCUSIGN_REDIRECT_URI].all? { |key| ENV[key].present? }
    end

    def initialize(batch)
      @batch = batch
      @auth = ENV['DOCUSIGN_SANDBOX'] == 'true' ? 'https://account-d.docusign.com' : 'https://account.docusign.com'
    end

    def authorize(state)
      raise Invalid, 'The DocuSign connection is unavailable.' unless self.class.enabled?

      verifier = SecureRandom.urlsafe_base64(48)
      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
      @batch.update!(connection: { verifier: }.to_json)
      query = { response_type: 'code', scope: 'signature', state:, client_id: ENV.fetch('DOCUSIGN_CLIENT_ID'),
                redirect_uri: ENV.fetch('DOCUSIGN_REDIRECT_URI'),
                code_challenge: challenge, code_challenge_method: 'S256' }
      "#{@auth}/oauth/auth?#{URI.encode_www_form(query)}"
    end

    def connect(code)
      raise Reconnect if code.blank?

      exchange(grant_type: 'authorization_code', code:, code_verifier: @batch.credentials.fetch('verifier'),
               redirect_uri: ENV.fetch('DOCUSIGN_REDIRECT_URI'))
      profile = json(get(URI("#{@auth}/oauth/userinfo")))
      accounts = profile.fetch('accounts').filter_map do |account|
        next unless account['account_id'].to_s.match?(ID) && valid_origin?(account['base_uri'])

        account.slice('account_id', 'account_name', 'base_uri')
      end
      raise Invalid, 'No accessible DocuSign account was returned.' if accounts.empty?

      accounts
    end

    def inventory
      query = { status: 'completed', from_to_status: 'completed', from_date: @batch.settings.fetch('from'),
                to_date: @batch.settings.fetch('through'), count: PAGE, start_position: @batch.cursor,
                include: 'recipients', order_by: 'completed', order: 'asc' }
      page = json(get(api("?#{URI.encode_www_form(query)}")))
      envelopes = page.fetch('envelopes', [])
      total = page['totalSetSize']&.to_i
      more = page['nextUri'].present? || (total && @batch.cursor + envelopes.size < total)
      raise Invalid, 'DocuSign returned an incomplete page.' if more && envelopes.empty?

      [envelopes, more, total]
    end

    def documents(id)
      raise Invalid, 'Invalid envelope ID.' unless id.match?(ID)

      Tempfile.create(['doc', '.zip'], binmode: true) do |file|
        get(api("/#{id}/documents/archive"), file:)
        file.flush
        Export.downloaded_files(file.path)
      end
    end

    private

    def valid_origin?(value)
      value.to_s.match?(%r{\Ahttps://[a-z0-9-]+\.docusign\.net/?\z}i)
    end

    def api(suffix)
      account = @batch.settings.fetch('account')
      origin = account.fetch('base_uri').delete_suffix('/')
      id = account.fetch('account_id')
      raise Invalid, 'Unsupported account location.' unless valid_origin?(origin) && id.match?(ID)

      URI("#{origin}/restapi/v2.1/accounts/#{id}/envelopes#{suffix}")
    end

    def exchange(form)
      request = Net::HTTP::Post.new(URI("#{@auth}/oauth/token"))
      request.basic_auth(ENV.fetch('DOCUSIGN_CLIENT_ID'), ENV.fetch('DOCUSIGN_CLIENT_SECRET'))
      request.set_form_data(form)
      result = json(execute(request))
      raise Reconnect if result['access_token'].blank?

      fields = result.slice('access_token', 'refresh_token')
      fields['refresh_token'] ||= form[:refresh_token]
      fields['expires'] = Time.current.to_i + result.fetch('expires_in', 3600).to_i
      @batch.update!(connection: fields.to_json)
    end

    def get(uri, file: nil)
      fields = @batch.credentials
      if fields['expires'].to_i <= Time.current.to_i + 90
        raise Reconnect if fields['refresh_token'].blank?

        exchange(grant_type: 'refresh_token', refresh_token: fields['refresh_token'])
        fields = @batch.credentials
      end

      request = Net::HTTP::Get.new(uri)
      request['Authorization'] = "Bearer #{fields.fetch('access_token')}"
      execute(request, file:)
    end

    def execute(request, file: nil)
      uri = request.uri
      output = file || String.new(encoding: Encoding::BINARY)
      limit = file ? Export::MAX_BYTES : 20.megabytes
      Net::HTTP.start(uri.host, 443, use_ssl: true, open_timeout: 10, read_timeout: 75, max_retries: 0) do |http|
        http.request(request) do |response|
          handle_status(response)
          response.read_body do |chunk|
            limit -= chunk.bytesize
            raise Invalid, 'DocuSign response exceeds the per-envelope or page limit.' if limit.negative?

            output << chunk
          end
        end
      end
      output
    rescue IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, SocketError
      raise Unavailable, 'DocuSign could not be reached.', cause: nil
    end

    def handle_status(response)
      case response.code.to_i
      when 200 then nil
      when 429
        delay = [response['Retry-After'].to_i, response['X-RateLimit-Reset'].to_i - Time.current.to_i].max
        raise Throttled, delay.positive? ? delay.clamp(5, 86_400) : 300
      when 401, 403 then raise Reconnect
      when 408, 500..599 then raise Unavailable, 'DocuSign is temporarily unavailable.'
      when 400
        raise Reconnect if response.uri&.path == '/oauth/token'

        raise Invalid, 'DocuSign refused the request. Check the account and date range.'
      else raise Invalid, 'DocuSign could not return this record.'
      end
    end

    def json(body)
      JSON.parse(body)
    rescue JSON::ParserError
      raise Unavailable, 'Could not read the DocuSign response.', cause: nil
    end
  end
end
