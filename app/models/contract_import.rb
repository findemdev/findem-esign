# frozen_string_literal: true

class ContractImport < ApplicationRecord
  belongs_to :account
  has_many :imported_contracts, dependent: :destroy
  has_one_attached :archive
  has_many_attached :parts
  has_many :items, class_name: 'ContractImportItem', dependent: :destroy

  encrypts :connection
  self.filter_attributes += [:connection]

  def self.owned_by(user)
    where(account_id: user.account_id, actor_subject: user.platform_subject)
  end

  def self.workflow(user, source, fallback)
    create!(account: user.account, actor_subject: user.platform_subject, actor_email: user.email,
            source:, fallback_subject: fallback, review: {}, settings: {}, phase: 'starting')
  end

  def counts
    items.group(:result).count
  end

  def running?
    phase.in?(%w[scanning publishing]) && !failure?
  end

  def wizard?
    source.present?
  end

  def credentials
    JSON.parse(connection || '{}')
  end

  def enqueue(delay = 0)
    ContractWizardJob.perform_in(delay, id, generation)
  end

  def self.for(user)
    owned_by(user).where(source: nil, queued_at: nil)
      .where(created_at: 30.minutes.ago..)
  end
end
