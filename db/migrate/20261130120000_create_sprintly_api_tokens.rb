# frozen_string_literal: true

# SPR-4696: personal API tokens (Sprintly::ApiTokens). Only a digest of each token is stored;
# the token itself is shown once, when it is created. `expires_on` is null for a token that
# does not expire.
#
# Every step is a no-op when its object exists, like the other migrations of this plugin: a
# tenant's dump may hold the table without its row in schema_migrations, and a failed migration
# stops the container from starting.
class CreateSprintlyApiTokens < ActiveRecord::Migration[6.1]
  def change
    create_table :sprintly_api_tokens, if_not_exists: true do |t|
      t.integer :user_id, null: false
      t.string :name, null: false, limit: 60
      t.string :token_digest, null: false, limit: 64
      t.string :token_prefix, null: false, limit: 20
      t.text :scopes, null: false
      t.text :project_ids
      t.date :expires_on
      t.datetime :revoked_on
      t.datetime :last_used_on
      t.string :last_used_ip, limit: 45
      t.datetime :created_on, null: false
    end
    add_index :sprintly_api_tokens, :token_digest, unique: true, if_not_exists: true
    add_index :sprintly_api_tokens, :user_id, if_not_exists: true
  end
end
