# frozen_string_literal: true

module Api
  module Platform
    class ContractDirectoriesController < ActionController::API
      wrap_parameters false

      def create
        response.headers['Cache-Control'] = 'no-store'
        stored = ContractArchive::Directory.store(request.raw_post, request.headers['X-Sign-Directory'])
        head(stored ? :no_content : :unauthorized)
      end
    end
  end
end
