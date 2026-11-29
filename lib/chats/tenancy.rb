# frozen_string_literal: true

require "active_support/isolated_execution_state"

module Chats
  # Opt-in tenant boundary: one process, many organizations, and no
  # conversation that can be read, found or written from the wrong one.
  #
  #   Chats.configure do |config|
  #     config.tenant = -> { Current.organization }   # nil (the default): no tenancy at all
  #   end
  #
  # With a resolver set (and the two columns `rails g chats:tenancy` adds):
  #
  #   - a conversation is STAMPED with the current tenant when it is created,
  #     and its messages inherit it (`tenant_type` / `tenant_id` on both
  #     tables, so a host can put row-level security on them);
  #   - Chats::Conversation and Chats::Message carry a default scope on the
  #     current tenant, so everything that reads them (`chat_with`, the
  #     inbox, unread counts, the engine's lookups, a host's own
  #     `Chats::Message.where(…)`) sees that tenant's rows and no others;
  #   - a direct conversation's identity includes the tenant, so the same
  #     pair has ONE thread per tenant, never one shared across them;
  #   - the per-messager streams (inbox, badge, dock) are named per tenant;
  #   - `chat_with` / `message!` refuse to cross tenants (Chats::TenantError).
  #
  # "No tenant" is a partition like any other: where the resolver answers
  # nil, the rows with no tenant are the visible ones. That is where the
  # rows of an install that predates tenancy live until they are moved
  # (Chats::Conversation#move_to_tenant!).
  #
  # Two blocks, for the code that runs outside a request:
  #
  #   Chats.with_tenant(organization) { alice.message!(desk, "hi") }   # a job, a console, an importer
  #   Chats.without_tenant { Chats::Conversation.count }               # every tenant: staff tools, backfills
  #
  # Nothing here touches ActiveRecord until tenancy is configured: with no
  # resolver, no default scope is installed, no column is read, and every
  # query is the one 0.7 ran.
  module Tenancy
    STATE = :chats_tenancy
    BROADCASTING = :chats_tenancy_broadcasting
    COLUMNS = %w[tenant_type tenant_id].freeze
    # The models that carry the tenant (and its default scope).
    MODELS = %w[Chats::Conversation Chats::Message].freeze
    # The jobs chats' own broadcasts are rendered in (see BroadcastJob).
    BROADCAST_JOBS = %w[
      Chats::InboxRefreshJob
      Turbo::Streams::ActionBroadcastJob
      Turbo::Streams::BroadcastJob
      Turbo::Streams::BroadcastStreamJob
    ].freeze
    JOB_KEY = "chats_tenant"
    # Where a tenant model remembers the default scope this module gave it.
    INSTALLED = :@chats_tenant_scope

    # What `Chats.without_tenant` puts in the execution state.
    BYPASS = Object.new.freeze
    private_constant :BYPASS

    class << self
      # Whether a tenant resolver is configured at all.
      def enabled?
        !Chats.config.tenant.nil?
      end

      # Inside `Chats.without_tenant`.
      def bypassed?
        state.equal?(BYPASS)
      end

      # Whether reads are scoped right now: tenancy on, and not bypassed.
      def scoping?
        enabled? && !bypassed?
      end

      # The tenant in force: the one `with_tenant` set, else the resolver's.
      # nil when tenancy is off, inside `without_tenant`, or when there is
      # none (the untenanted partition).
      def current
        return nil unless enabled?

        override = state
        return nil if override.equal?(BYPASS)
        return override.first if override

        Chats.config.tenant.call
      end

      # Run the block as +tenant+ (nil: the untenanted partition). The host's
      # `config.around_tenant` wraps it, so whatever the host needs set for
      # that tenant's rows to be visible (a Current attribute its resolver
      # reads, the session variable its row-level security policy compares)
      # is set too. A plain `yield` when tenancy is off, so a product gem can
      # call it without asking.
      def with(tenant, &)
        return yield unless enabled?

        switch([tenant]) { around(tenant, &) }
      end

      # Run the block with no tenant scope at all: every tenant's rows.
      # For staff tools and backfills. New conversations written in here
      # carry the tenant they are given explicitly, or none.
      def without(&)
        return yield unless enabled?

        switch(BYPASS, &)
      end

      # The default scope of Chats::Conversation and Chats::Message: nil (no
      # clause, the relation as it was) unless reads are scoped right now.
      def scope(relation)
        return nil unless scoping?

        ensure_columns!(relation.klass)
        relation.where(relation.klass.table_name => columns_for(current))
      end

      # +relation+ narrowed to the current tenant, for the few queries the
      # gem builds `unscoped` (a derived table, a correlated subquery).
      def scoped(relation)
        scope(relation) || relation
      end

      # { tenant_type:, tenant_id: } for +tenant+ (both nil for none).
      def columns_for(tenant)
        { tenant_type: tenant&.class&.polymorphic_name, tenant_id: tenant&.id }
      end

      # A comparable identity for a tenant record (nil for none), so two
      # tenants are compared without loading either.
      def key_for(tenant)
        tenant && [tenant.class.polymorphic_name, tenant.id.to_s]
      end

      # The same identity, read from a row's own columns.
      def key_of(record)
        return nil unless record.has_attribute?("tenant_id") && record.tenant_id

        [record.tenant_type, record.tenant_id.to_s]
      end

      # Whether +record+ (a conversation, a message) is in the tenant in
      # force. Always true when reads aren't scoped.
      def current?(record)
        return true unless scoping?

        key_of(record) == key_for(current)
      end

      # THE write guard: raise Chats::TenantError unless +record+ (a
      # conversation, a message) is the tenant in force's. Every tenanted
      # write goes through it, from the models' own callbacks (see
      # Chats::Conversation, Message, Participant, Reaction): a record
      # loaded as one tenant is never changed as another. Nothing is asked
      # without a resolver or inside `Chats.without_tenant`.
      #
      # A persisted record is judged by the tenant its ROW has now, read at
      # the guard (one primary-key read per guarded write, and only with a
      # resolver), not by what the instance remembers: an instance loaded
      # before its conversation moved to another tenant must not write
      # there. A new record has no row yet and is judged by its attributes.
      def guard!(record)
        return unless scoping?
        return if record && stored_key_of(record) == key_for(current)

        raise Chats::TenantError, "that conversation belongs to another tenant"
      end

      # The tenant a messager or a subject BELONGS to: whatever its
      # `chat_tenant` answers. Most don't answer (a global `User` who may be
      # a customer of two organizations): they belong to none, may converse
      # in any, and their conversations are kept apart per tenant.
      def tenant_of(record)
        record.try(:chat_tenant)
      end

      # Whether +record+ may take part in a conversation of the tenant +key+
      # names (the one in force, unless another is given): it belongs to no
      # tenant, or to that one.
      def admits?(record, key: key_for(current))
        return true unless scoping?

        own = tenant_of(record)
        own.nil? || key_for(own) == key
      end

      # Raise Chats::TenantError unless every record may take part in a
      # conversation of that tenant.
      def refuse_foreign!(*records, key: key_for(current))
        return unless scoping?

        foreign = records.flatten.compact.find { |record| !admits?(record, key: key) }
        return if foreign.nil?

        raise Chats::TenantError, "#{foreign.class.name} #{foreign.id} belongs to another tenant"
      end

      # Run a broadcast as the tenant of the row it announces, and mark the
      # jobs it enqueues to carry that tenant (BroadcastJob). A plain yield
      # when tenancy is off.
      def broadcasting(record, &)
        return yield unless enabled?

        previous = ActiveSupport::IsolatedExecutionState[BROADCASTING]
        ActiveSupport::IsolatedExecutionState[BROADCASTING] = true
        begin
          with(record.own_tenant, &)
        ensure
          ActiveSupport::IsolatedExecutionState[BROADCASTING] = previous
        end
      end

      def broadcasting?
        ActiveSupport::IsolatedExecutionState[BROADCASTING] == true
      end

      # Put the default scope on the tenant models and teach the broadcast
      # jobs to carry the tenant. Called by the engine on every boot and
      # reload when `config.tenant` is set; idempotent.
      def install!
        MODELS.each do |name|
          model = name.constantize
          next if model.instance_variable_get(INSTALLED)

          # `default_scope` is a private macro; this is the model declaring
          # it. What was installed is remembered ON the class, so a class
          # reloaded in development (a new object) is scoped afresh.
          model.instance_exec { default_scope { Chats::Tenancy.scope(self) } }
          model.instance_variable_set(INSTALLED, model.default_scopes.last)
        end

        BROADCAST_JOBS.each do |name|
          job = name.safe_constantize
          job.include(BroadcastJob) if job && !job.include?(BroadcastJob)
        end
        self
      end

      # Take the default scope back off (the test suite's teardown: a model
      # with any default scope skips ActiveRecord's cached `find`).
      def uninstall! # :nodoc:
        MODELS.each do |name|
          model = name.constantize
          installed = model.instance_variable_get(INSTALLED)
          next if installed.nil?

          model.default_scopes = model.default_scopes.reject { |default| default.equal?(installed) }
          model.instance_variable_set(INSTALLED, nil)
        end
        self
      end

      # Fail with the fix, not with a missing-attribute error three frames
      # down: the resolver is set and the migration hasn't run.
      def ensure_columns!(model)
        return if (COLUMNS - model.column_names).empty?

        raise Chats::ConfigurationError,
              "config.tenant is set but #{model.table_name} has no tenant columns. " \
              "Run `rails generate chats:tenancy` and `rails db:migrate`."
      end

      private

      # The tenant in the row right now; the instance's own for a record
      # that isn't saved yet (or whose row is already gone).
      def stored_key_of(record)
        return key_of(record) unless record.persisted?

        stored = record.class.unscoped.where(record.class.primary_key => record.id).pick(*COLUMNS)
        return key_of(record) if stored.nil?

        stored.last && [stored.first, stored.last.to_s]
      end

      def state
        ActiveSupport::IsolatedExecutionState[STATE]
      end

      def switch(value)
        previous = state
        ActiveSupport::IsolatedExecutionState[STATE] = value
        yield
      ensure
        ActiveSupport::IsolatedExecutionState[STATE] = previous
      end

      # The host's `config.around_tenant`, which must run the work it is
      # given exactly once; the block's own value is what comes back.
      def around(tenant)
        hook = Chats.config.around_tenant
        return yield if hook.nil?

        ran = false
        result = nil
        hook.call(tenant, lambda {
          ran = true
          result = yield
        })
        raise Chats::ConfigurationError, "config.around_tenant must call the work it is given" unless ran

        result
      end
    end

    # Carries the tenant from where a job is enqueued to where it runs:
    #
    #   class ChatsUnreadEmailJob < ApplicationJob
    #     include Chats::TenantJob
    #
    #     def perform(message) … end   # found, and run, as the tenant it was enqueued in
    #   end
    #
    # The tenant rides in the job's own data (a GlobalID) and is back in
    # force (`Chats.with_tenant`, `config.around_tenant` included) BEFORE
    # the arguments are deserialized, which matters: a Chats::Message
    # argument is looked up through the tenant scope, and under row-level
    # security through the policy. A job enqueued where tenancy is off, or
    # run with `perform_now`, is untouched.
    module Job
      def serialize
        data = super
        return data unless chats_carry_tenant?

        data.merge(JOB_KEY => Chats::Tenancy.current&.to_global_id&.to_s)
      end

      def deserialize(job_data)
        super
        @chats_tenant = [job_data[JOB_KEY]] if job_data.key?(JOB_KEY)
      end

      def perform_now
        return super unless chats_tenant_carried?

        Chats::Tenancy.with(chats_located_tenant) { super }
      end

      # GlobalID finds an argument whatever the tenant scope, so a record
      # that changed tenant between `perform_later` and now (a conversation
      # moved) would be handed to a job running as the tenant it left. It
      # isn't: the job raises Chats::TenantError before `perform`, inside
      # ActiveJob's own error handling (`discard_on Chats::TenantError` if
      # that is what you want of it).
      def self.included(base)
        base.before_perform :chats_refuse_foreign_arguments! if base.respond_to?(:before_perform)
      end

      def chats_refuse_foreign_arguments! # :nodoc:
        return unless chats_tenant_carried?
        return unless chats_tenanted_arguments(arguments).any? { |record| !Chats::Tenancy.current?(record) }

        chats_foreign_argument!
      end

      private

      def chats_tenant_carried?
        defined?(@chats_tenant) && @chats_tenant && Chats::Tenancy.enabled?
      end

      def chats_foreign_argument!
        raise Chats::TenantError, "#{self.class.name} was enqueued for a record that is another tenant's now"
      end

      # Every conversation and message among the arguments, however nested
      # (a broadcast's `locals:`).
      def chats_tenanted_arguments(value)
        case value
        when Chats::Conversation, Chats::Message then [value]
        when Array then value.flat_map { |item| chats_tenanted_arguments(item) }
        when Hash then chats_tenanted_arguments(value.values)
        else []
        end
      end

      def chats_carry_tenant?
        Chats::Tenancy.scoping?
      end

      # The tenant the job was enqueued in. One that no longer exists runs
      # the job with none: its arguments then fail to deserialize, which is
      # what `discard_on ActiveJob::DeserializationError` is for.
      def chats_located_tenant
        gid = @chats_tenant.first
        gid && GlobalID::Locator.locate(gid)
      rescue ActiveRecord::RecordNotFound
        nil
      end
    end

    # The same, for the jobs chats' own broadcasts run in, three of which
    # are turbo-rails' and serve the host's broadcasts too: only a job
    # enqueued by Chats::Broadcasts carries a tenant.
    module BroadcastJob
      include Job

      def self.included(base)
        base.before_perform :chats_refuse_foreign_arguments!
      end

      private

      # A broadcast about a record that left the tenant it was enqueued in
      # is not sent (its stream is the old tenant's): the job is skipped.
      def chats_foreign_argument!
        throw :abort
      end

      def chats_carry_tenant?
        Chats::Tenancy.broadcasting?
      end
    end
  end

  # The name a host includes (see Chats::Tenancy::Job).
  TenantJob = Tenancy::Job
end
