# frozen_string_literal: true

# Host-side fixtures for tenancy and guests:
#   organizations  the TENANT (what `config.tenant` resolves to)
#   visitors       a GUEST messager: a class that is not `config.messager_class`,
#                  with no name and no avatar of its own — the visitor of a
#                  chat widget. It may belong to an organization
#                  (`chat_tenant`), which is how the suite proves a
#                  tenant-bound messager can't be seated in another tenant.
class CreateOrganizationsAndVisitors < ActiveRecord::Migration[7.1]
  def change
    create_table :organizations do |t|
      t.string :name, null: false
      t.timestamps
    end

    create_table :visitors do |t|
      t.string :email
      t.references :organization, null: true
      t.timestamps
    end
  end
end
