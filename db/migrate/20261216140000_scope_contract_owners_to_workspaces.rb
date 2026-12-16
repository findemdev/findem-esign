# frozen_string_literal: true

class ScopeContractOwnersToWorkspaces < ActiveRecord::Migration[8.1]
  def change
    # A null destination means the owner belongs to the archive's own workspace.
    %i[imported_contracts contract_assignments].each do |table|
      add_column table, :owner_tenant, :string
      add_column table, :owner_org_name, :string
    end
    add_index :imported_contracts, %i[owner_tenant owner_subject completed_at],
              name: 'imported_contracts_by_external_owner', where: 'owner_tenant IS NOT NULL'
  end
end
