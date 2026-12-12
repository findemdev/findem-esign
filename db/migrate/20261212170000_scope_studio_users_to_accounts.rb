# frozen_string_literal: true

class ScopeStudioUsersToAccounts < ActiveRecord::Migration[8.1]
  def up
    # Existing users keep their IDs and email addresses. Only a verified Studio sign-in can bind a subject.
    add_column :users, :platform_subject, :string
    add_index :users, %i[account_id platform_subject], unique: true
    add_index :users, %i[account_id email], unique: true

    # Password users, unbound users and API senders still share a single global email namespace.
    if connection.supports_partial_index?
      add_index :users, :email, unique: true, where: 'platform_subject IS NULL', name: 'index_users_on_unbound_email'
    else
      # MySQL has no partial indexes. A unique index allows any number of NULLs.
      add_column :users, :unbound_email, :virtual, type: :string,
                                                   as: 'CASE WHEN platform_subject IS NULL THEN email END'
      add_index :users, :unbound_email, unique: true
    end

    remove_index :users, name: 'index_users_on_email'
  end

  def down
    # Restore this first. Once an email is used in multiple workspaces, rollback must stop without losing users.
    add_index :users, :email, unique: true
    remove_index :users, name: 'index_users_on_unbound_email'
    remove_column :users, :unbound_email unless connection.supports_partial_index?
    remove_index :users, %i[account_id email]
    remove_index :users, %i[account_id platform_subject]
    remove_column :users, :platform_subject
  end
end
