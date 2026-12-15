# frozen_string_literal: true

class CreateContractArchive < ActiveRecord::Migration[8.1]
  def change
    create_table :contract_imports do |t|
      t.references :account, null: false, foreign_key: true
      t.string :actor_subject, null: false
      t.string :actor_email, null: false
      t.string :fallback_subject, null: false
      t.json :review, null: false
      t.datetime :queued_at
      t.string :failure
      t.datetime :confirmed_at
      t.timestamps
    end

    create_table :imported_contracts do |t|
      t.references :account, null: false, foreign_key: true
      t.references :contract_import, null: false, foreign_key: true
      t.string :envelope_id, null: false
      t.string :subject, null: false
      t.string :sender_email
      t.text :signers
      t.datetime :completed_at, null: false
      t.string :owner_subject, null: false
      t.string :owner_email, null: false
      t.boolean :needs_review, null: false, default: false
      t.string :source_digest, null: false
      t.timestamps
      t.index %i[account_id envelope_id], unique: true
      t.index %i[account_id owner_subject completed_at], name: 'index_imported_contracts_by_owner'
    end

    create_table :contract_assignments do |t|
      t.references :imported_contract, null: false, foreign_key: true
      t.string :actor_subject, null: false
      t.string :actor_email, null: false
      t.string :owner_subject, null: false
      t.string :owner_email, null: false
      t.string :reason, null: false
      t.timestamps
    end
  end
end
