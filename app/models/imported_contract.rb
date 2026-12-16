# frozen_string_literal: true

# An external record has no submitters, signing links, notifications or generated completion events.
class ImportedContract < ApplicationRecord
  belongs_to :account
  belongs_to :contract_import
  has_many :contract_assignments, dependent: :destroy
  has_many_attached :originals

  scope :recent, -> { order(completed_at: :desc, id: :desc) }

  def self.search(query)
    return all if query.blank?

    pattern = "%#{sanitize_sql_like(query.to_s.downcase, '!')}%"
    where(%w[subject sender_email owner_email signers envelope_id].map do |field|
      "LOWER(#{field}) LIKE :pattern ESCAPE '!'"
    end.join(' OR '), pattern:)
  end

  def assign_owner!(actor, subject, email, reason, tenant: nil, org_name: nil)
    attributes = { owner_subject: subject, owner_email: email, owner_tenant: tenant, owner_org_name: org_name }
    update!(**attributes, needs_review: reason == 'unmatched')
    contract_assignments.create!(**attributes, actor_subject: actor.platform_subject, actor_email: actor.email, reason:)
  end
end
