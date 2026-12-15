# frozen_string_literal: true

class ContractImportItem < ApplicationRecord
  belongs_to :contract_import
  has_many_attached :originals

  def attributes_for_contract
    details.symbolize_keys.merge(envelope_id:)
  end
end
