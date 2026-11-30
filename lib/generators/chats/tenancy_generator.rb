# frozen_string_literal: true

require "rails/generators/base"
require "rails/generators/active_record"

module Chats
  module Generators
    # `rails generate chats:tenancy` — the one migration multi-tenancy needs:
    # a nullable polymorphic `tenant` on chats_conversations and
    # chats_messages. For a new install and an existing one alike, and only
    # for a host that wants a tenant boundary: `chats:install` and
    # `chats:upgrade` never write it, and nothing in the gem reads the
    # columns until `config.tenant` is set.
    class TenancyGenerator < Rails::Generators::Base
      include ActiveRecord::Generators::Migration

      source_root File.expand_path("templates", __dir__)
      desc "Add the tenant columns chats' opt-in multi-tenancy needs (config.tenant)"

      def self.next_migration_number(dir)
        ActiveRecord::Generators::Base.next_migration_number(dir)
      end

      def create_tenant_migration
        migration_template "add_tenant_to_chats.rb.erb", File.join(db_migrate_path, "add_tenant_to_chats.rb")
      end

      def display_post_install_message
        say "\n💬 chats tenancy migration copied.", :green
        say "\n  1. Run 'rails db:migrate'. Existing rows keep working, with no tenant."
        say "  2. Say who the tenant is, in config/initializers/chats.rb:"
        say "       config.tenant = -> { Current.organization }"
        say "       config.around_tenant = ->(tenant, work) { Current.set(organization: tenant) { work.call } }"
        say "  3. Move the conversations you already have to their tenant:"
        say "       Chats.without_tenant { conversation.move_to_tenant!(organization) }"
        say "  4. See the README's \"Multi-tenancy\" for jobs and row-level security, and"
        say "     https://github.com/rameerez/chats/blob/main/docs/tenancy.md for the whole upgrade.\n", :green
      end

      private

      def migration_version
        "[#{ActiveRecord::VERSION::STRING.to_f}]"
      end
    end
  end
end
