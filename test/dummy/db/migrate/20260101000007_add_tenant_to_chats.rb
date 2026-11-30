# frozen_string_literal: true

# The dummy host mirrors what `rails g chats:tenancy` writes: a nullable
# polymorphic tenant on conversations and messages. The columns sit unused
# for almost the whole suite (no `config.tenant`), which is the point: an
# install that has them and one that doesn't must behave the same until a
# resolver is set. (That the gem never names them without one is asserted
# statement by statement in test/tenancy_test.rb.)
class AddTenantToChats < ActiveRecord::Migration[7.1]
  TABLES = {
    chats_conversations: "index_chats_conversations_on_tenant",
    chats_messages: "index_chats_messages_on_tenant"
  }.freeze

  def up
    TABLES.each do |table, index|
      unless column_exists?(table, :tenant_type)
        add_reference table, :tenant, polymorphic: true, null: true, type: chats_foreign_key_type, index: false
      end

      next if index_exists?(table, %i[tenant_type tenant_id], name: index)

      add_index table, %i[tenant_type tenant_id], name: index
    end
  end

  def down
    TABLES.each do |table, index|
      remove_index table, name: index if index_exists?(table, %i[tenant_type tenant_id], name: index)

      next unless column_exists?(table, :tenant_type)

      remove_column table, :tenant_type
      remove_column table, :tenant_id
    end
  end

  private

  def chats_foreign_key_type
    config = Rails.configuration.generators
    config.options[config.orm][:primary_key_type] || :bigint
  end
end
