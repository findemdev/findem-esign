# frozen_string_literal: true

class AddContractImportWizard < ActiveRecord::Migration[8.1]
  def change
    change_table :contract_imports, bulk: true do |t|
      t.string :source
      t.string :phase
      t.text :connection
      t.json :settings
      t.bigint :received, default: 0, null: false
      t.integer :cursor, default: 0, null: false
      t.datetime :retry_at
      t.integer :generation, default: 0, null: false
    end

    create_table :contract_import_items do |t|
      t.references :contract_import, null: false, foreign_key: true
      t.string :envelope_id, null: false
      t.string :sender_email
      t.json :details, null: false
      t.string :result, default: 'pending', null: false
      t.string :error
      t.timestamps
      t.index %i[contract_import_id envelope_id], unique: true, name: 'unique_envelope_in_import'
      t.index %i[contract_import_id result id], name: 'contract_import_pending'
    end
  end
end
