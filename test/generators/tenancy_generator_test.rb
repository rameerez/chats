# frozen_string_literal: true

require "test_helper"
require "rails/generators/test_case"
require "generators/chats/tenancy_generator"
require "generators/chats/upgrade_generator"
require "generators/chats/install_generator"

# `rails generate chats:tenancy` — the one migration opt-in multi-tenancy
# needs, for a new install and an existing one alike.
class TenancyGeneratorTest < Rails::Generators::TestCase
  tests Chats::Generators::TenancyGenerator
  destination File.expand_path("../../tmp/generators", __dir__)
  setup :prepare_destination

  test "writes the tenant migration: a nullable polymorphic tenant on conversations and messages, indexed" do
    run_generator

    assert_migration "db/migrate/add_tenant_to_chats.rb" do |migration|
      assert_match(/class AddTenantToChats < ActiveRecord::Migration\[\d+\.\d+\]/, migration)
      assert_match(/chats_conversations: "index_chats_conversations_on_tenant"/, migration)
      assert_match(/chats_messages: "index_chats_messages_on_tenant"/, migration)

      # Nullable, so every existing row stays valid, with no tenant.
      assert_match(/add_reference table, :tenant, polymorphic: true, null: true, type: chats_foreign_key_type/,
                   migration)
      # Guarded on both sides, and uuid/bigint adaptive like the install migration.
      assert_match(/unless column_exists\?\(table, :tenant_type\)/, migration)
      assert_match(/next if index_exists\?\(table, \[ :tenant_type, :tenant_id \], name: index\)/, migration)
      assert_match(/config\.options\[config\.orm\]\[:primary_key_type\] \|\| :bigint/, migration)
      assert_match(/def down/, migration)
    end

    # Migrations only: the initializer a host owns is theirs.
    assert_no_file "config/initializers/chats.rb"
  end

  test "says what to do next: migrate, name the tenant, move the rows that exist" do
    output = run_generator

    assert_match(/config\.tenant = -> \{ Current\.organization \}/, output)
    assert_match(/config\.around_tenant/, output)
    assert_match(/move_to_tenant!/, output)
  end

  test "running twice doesn't duplicate the migration" do
    run_generator
    run_generator

    assert_equal 1, Dir[File.join(destination_root, "db/migrate/*_add_tenant_to_chats.rb")].size
  end

  test "the migration adds both columns and both indexes, leaves every row untenanted, and reverses" do
    run_generator

    with_scratch_database do |connection|
      %i[chats_conversations chats_messages].each { |table| connection.create_table(table) { |t| t.text :body } }
      connection.execute("INSERT INTO chats_conversations (body) VALUES ('from before')")
      connection.execute("INSERT INTO chats_messages (body) VALUES ('from before')")
      migration = generated_migration

      migration.exec_migration(connection, :up)
      migration.exec_migration(connection, :up) # again: guarded, no error

      %i[chats_conversations chats_messages].each do |table|
        assert connection.column_exists?(table, :tenant_type)
        assert connection.column_exists?(table, :tenant_id)
        assert connection.index_exists?(table, %i[tenant_type tenant_id], name: "index_#{table}_on_tenant")
        assert_equal 1, connection.select_value("SELECT COUNT(*) FROM #{table} WHERE tenant_id IS NULL")
      end

      migration.exec_migration(connection, :down)
      migration.exec_migration(connection, :down) # guarded too

      %i[chats_conversations chats_messages].each do |table|
        assert_not connection.column_exists?(table, :tenant_type)
        assert_equal "from before", connection.select_value("SELECT body FROM #{table}")
      end
    end
  end

  test "the dummy host's migration is the one the generator writes" do
    run_generator
    generated = File.read(Dir[File.join(destination_root, "db/migrate/*_add_tenant_to_chats.rb")].first)
    dummy = File.read(File.expand_path("../dummy/db/migrate/20260101000007_add_tenant_to_chats.rb", __dir__))
    body = lambda do |source|
      source[/^  TABLES = .*\z/m].gsub(/\[ :tenant_type, :tenant_id \]|%i\[tenant_type tenant_id\]/, "COLUMNS")
                                 .gsub(/^\s*#.*\n/, "").gsub(/\n{2,}/, "\n")
    end

    assert_equal body.call(generated), body.call(dummy)
  end

  # Tenancy is opt-in: neither of the other two generators writes its migration.
  test "chats:install and chats:upgrade never write the tenant migration" do
    Rails::Generators.invoke("chats:install", [], destination_root: destination_root, behavior: :invoke)
    Rails::Generators.invoke("chats:upgrade", [], destination_root: destination_root, behavior: :invoke)

    assert_empty Dir[File.join(destination_root, "db/migrate/*tenant*")]
    assert_no_match(/tenant_type|tenant_id/,
                    File.read(Dir[File.join(destination_root, "db/migrate/*_create_chats_tables.rb")].first))
  end

  class ScratchDatabase < ActiveRecord::Base
    self.abstract_class = true
  end

  private

  def with_scratch_database(&)
    ScratchDatabase.establish_connection(adapter: "sqlite3", database: ":memory:")
    ScratchDatabase.connection_pool.with_connection(&)
  ensure
    ScratchDatabase.remove_connection
  end

  def generated_migration
    path = Dir[File.join(destination_root, "db/migrate/*_add_tenant_to_chats.rb")].first
    namespace = Module.new
    namespace.module_eval(File.read(path), path)
    namespace::AddTenantToChats.new
  end
end
