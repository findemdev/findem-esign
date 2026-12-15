# frozen_string_literal: true

# The platform's sign-in hand-off (PlatformSessions): a valid token signs its person in to their tenant's account, in a
# fresh session, and lands on `next`; a refusal is a page that sends them back to the platform.
class PlatformSessionsController < ApplicationController
  skip_before_action :maybe_redirect_to_setup
  skip_before_action :authenticate_user!
  skip_authorization_check

  # The browser may still hold a session whose time is up (User#timedout?). This sign-in replaces it, so the check that
  # would end it first is skipped here, and the sign-in is forced when it is the same person.
  prepend_before_action { request.env['devise.skip_timeoutable'] = true }

  def show
    response.headers['Cache-Control'] = 'no-store'
    response.headers['Referrer-Policy'] = 'no-referrer'

    return render 'errors/404', status: :not_found, layout: false if Docuseal.platform_api_token.blank?

    claims = PlatformSessions.verify!(params[:token])
    user = PlatformSessions.user_for!(claims)

    reset_session
    sign_in(user, force: true)
    session[:contract_directory] = claims['jti'] if user.role == User::ADMIN_ROLE

    redirect_to PlatformSessions.next_path(params[:next])
  rescue PlatformSessions::Refused => e
    render :error, status: e.status, locals: { reason: e.status }
  rescue Docuseal::InvalidAtsPlatformConfiguration
    render :error, status: :service_unavailable, locals: { reason: :service_unavailable }
  end
end
