# frozen_string_literal: true

require "test_helper"

# Opt-in multi-tenancy (Chats::Tenancy): `config.tenant` set, the two tenant
# columns present. A global `User` who is a customer of two organizations is
# the case the whole design is measured against: their conversations must
# never merge, be listed, be counted, be found or be written across them.
#
# The other half, an app with no `config.tenant`, is the rest of the suite;
# the first tests here pin down that such an app never names a tenant column.
class TenancyTest < ActiveSupport::TestCase
  include ActionView::RecordIdentifier

  setup do
    # Each test here says when tenancy starts (the suite may be running
    # inside a tenant: CHATS_TEST_TENANT, see test_helper).
    Chats::Tenancy.uninstall!
    Chats.config.tenant = nil
    @acme = create_organization(name: "Acme")
    @globex = create_organization(name: "Globex")
    @alice = create_user(name: "Alice")
    @bob = create_user(name: "Bob")
    @desk = create_desk(name: "Support")
  end

  # --- Off: nothing changes ---------------------------------------------------

  test "without config.tenant, on a schema without the columns, everything works and nothing names a tenant" do
    listing = create_listing
    statements = without_tenant_columns do
      capture_sql do
        conversation = @alice.chat_with(@bob, about: listing)
        @alice.message!(conversation, "hola", metadata: { "via" => "test" })
        conversation.post_system_message!("a note", at: 1.minute.ago)
        @bob.chats.to_a
        @bob.unread_chats_count
        Chats::Inbox.for(@bob).rows
        conversation.typing!(by: @alice)
        conversation.participant_for(@bob).read!
        conversation.participant_for(@bob).reseat!(create_user(name: "Carol"), messages: true)
        Chats::Message.last_human_in([conversation]).to_a
        Chats::Conversation.with_human_messages.to_a
        assert_nil conversation.tenant
        perform_enqueued_jobs
      end
    end

    assert_operator statements.size, :>, 20
    assert_empty statements.grep(/tenant/i), "a single-tenant app must not need the tenant columns"
  end

  test "without config.tenant no default scope is installed, and no read names a tenant column" do
    reads = capture_sql do
      conversation = @alice.message!(@bob, "hola").conversation
      @bob.chats.to_a
      @bob.unread_chats_count
      Chats::Conversation.find(conversation.id)
    end.grep_v(/\AINSERT/) # an INSERT lists every column the table has

    assert_empty reads.grep(/tenant/i)
    assert_empty Chats::Conversation.default_scopes
    assert_empty Chats::Message.default_scopes
  end

  test "without config.tenant the blocks are plain yields and the stream names are the ones they always were" do
    assert_not Chats::Tenancy.enabled?
    assert_nil Chats.current_tenant
    assert_equal :ran, Chats.with_tenant(@acme) { :ran }
    assert_equal(:ran, Chats.without_tenant { :ran })
    assert_nil(Chats.with_tenant(@acme) { Chats.current_tenant })
    assert_equal [@alice, :chats_inbox], Chats.stream_for(@alice, :chats_inbox)

    conversation = @alice.chat_with(@bob)
    assert_nil conversation.tenant
    assert_equal Chats::Conversation.direct_key_for([@alice, @bob]), conversation.direct_key
    assert_not_includes conversation.direct_key, "tenant"
  end

  test "config.tenant and config.around_tenant must be callable, and nil turns them off" do
    assert_raises(Chats::ConfigurationError) { Chats.config.tenant = :organization }
    assert_raises(Chats::ConfigurationError) { Chats.config.around_tenant = "Current" }

    Chats.config.tenant = -> { @acme }
    assert Chats::Tenancy.enabled?
    Chats.config.tenant = nil
    assert_not Chats::Tenancy.enabled?
  end

  test "a resolver without the columns fails with the fix, not with a missing attribute" do
    with_tenancy(@acme)

    Chats::Conversation.stub(:column_names, %w[id kind]) do
      error = assert_raises(Chats::ConfigurationError) { @alice.chat_with(@bob) }
      assert_match(/rails generate chats:tenancy/, error.message)
    end
  end

  test "the engine installs the scope and the job module at boot and on reload, only when a resolver is set" do
    Rails.application.reloader.prepare!
    assert_empty Chats::Conversation.default_scopes, "no resolver: nothing is installed"

    Chats.config.tenant = -> { @acme }
    2.times { Rails.application.reloader.prepare! } # a reload must not stack a second scope

    assert_equal 1, Chats::Conversation.default_scopes.size
    assert_equal 1, Chats::Message.default_scopes.size
    [Chats::InboxRefreshJob, Turbo::Streams::ActionBroadcastJob, Turbo::Streams::BroadcastJob].each do |job|
      assert_includes job.ancestors, Chats::Tenancy::BroadcastJob
    end
    assert_equal @acme, @alice.chat_with(@bob).tenant
  end

  # --- Stamping ---------------------------------------------------------------

  test "a conversation is stamped with the tenant in force, and its messages inherit it" do
    with_tenancy(@acme)

    conversation = @alice.chat_with(@bob)
    message = @alice.message!(conversation, "hola")
    note = conversation.post_system_message!("Ride cancelled")
    group = @alice.chat_with(@bob, @desk, title: "Trip")

    assert_equal @acme, conversation.tenant
    assert_equal @acme, group.tenant
    [message, note].each do |row|
      assert_equal ["Organization", @acme.id], [row.reload.tenant_type, row.tenant_id]
    end
  end

  test "no tenant is a partition of its own: what the resolver answering nil sees" do
    legacy = @alice.chat_with(@bob) # before tenancy: no tenant
    @alice.message!(legacy, "from before")
    with_tenancy(nil)

    assert_equal [legacy], @alice.chats.to_a
    assert_nil @alice.chat_with(@bob).tenant
    assert_equal legacy, @alice.chat_with(@bob)

    self.current_organization = @acme
    assert_empty @alice.chats.to_a
    assert_not_equal legacy, @alice.chat_with(@bob)
  end

  # --- One person, two tenants -----------------------------------------------

  test "the same pair has one direct conversation per tenant, never one shared" do
    with_tenancy(@acme)
    in_acme = @alice.chat_with(@desk)
    assert_equal in_acme, @alice.chat_with(@desk), "find-or-create still finds, within the tenant"

    self.current_organization = @globex
    in_globex = @alice.chat_with(@desk)

    assert_not_equal in_acme, in_globex
    assert_equal @globex, in_globex.tenant
    assert_not_equal in_acme.direct_key, in_globex.direct_key
    assert_equal in_globex, Chats::Conversation.direct_between(@alice, @desk)
    assert_nil Chats::Conversation.find_by(id: in_acme.id), "the other tenant's is not findable at all"
  end

  test "the inbox, the unread count and the per-row counts are the tenant's alone" do
    with_tenancy(@acme)
    in_acme = @desk.message!(@alice, "your Acme order").conversation
    self.current_organization = @globex
    in_globex = @desk.message!(@alice, "your Globex invoice").conversation
    @bob.message!(@alice, "hi from Globex")

    assert_equal 2, @alice.unread_chats_count
    assert_equal [in_globex.id], Chats::Inbox.for(@alice, with: @desk).conversations.map(&:id)
    assert_equal({ in_globex.id => 1 }, Chats::Conversation.unread_counts_for(@alice, [in_acme.id, in_globex.id]))

    self.current_organization = @acme
    assert_equal [in_acme], @alice.chats.to_a
    assert_equal 1, @alice.unread_chats_count
    assert @alice.unread_chats?
    rows = Chats::Inbox.for(@alice).rows
    assert_equal 1, rows.size
    assert_equal [in_acme], rows.first.conversations, "the stack holds this tenant's thread only"
    assert_equal 1, rows.first.unread_count
    assert_equal 1, rows.first.open_count
  end

  test "a stacked inbox with several counterparts works under the scope" do
    with_tenancy(@acme)
    billing = create_desk(name: "Billing")
    [@desk, billing].each { |desk| desk.message!(@alice, "from #{desk.name}") }
    @bob.message!(@alice, "plain row")
    Chats.with_tenant(@globex) { @desk.message!(@alice, "elsewhere") }

    rows = Chats::Inbox.for(@alice).rows
    assert_equal 3, rows.size
    assert_equal 2, rows.grep(Chats::InboxGroup).size
    assert_equal 1, Chats::Inbox.for(@alice, query: "billing").rows.size
    assert_equal 3, Chats::Inbox.for(@alice).unread_count
  end

  test "messages are scoped too: by id, through scopes, and in the batch readers" do
    with_tenancy(@acme)
    in_acme = @alice.message!(@bob, "acme words")
    self.current_organization = @globex
    in_globex = @alice.message!(@bob, "globex words")

    assert_equal [in_globex], Chats::Message.human.to_a
    assert_raises(ActiveRecord::RecordNotFound) { Chats::Message.find(in_acme.id) }
    assert_empty Chats::Message.last_human_in([in_acme.conversation_id]).to_a, "foreign ids give nothing away"
    assert_equal [in_globex], Chats::Message.last_human_in(@alice.chats).to_a
    assert_equal [in_globex.conversation], Chats::Conversation.with_human_messages.to_a
    assert_equal in_globex, in_globex.conversation.last_human_message
  end

  # --- Refusing to cross ------------------------------------------------------

  test "a conversation found as one tenant is not written to as another" do
    with_tenancy(@acme)
    conversation = @alice.chat_with(@bob)
    self.current_organization = @globex

    # One error class for every write across the boundary, a send included.
    assert_raises(Chats::TenantError) { @alice.message!(conversation, "wrong door") }
    assert_raises(Chats::TenantError) { conversation.post_system_message!("wrong door") }
    assert_raises(Chats::TenantError) { conversation.messages.new(sender: @alice, body: "wrong door").save }
    assert_raises(Chats::TenantError) { conversation.messages.new(sender: @alice, body: "").valid? }
    assert_equal(0, Chats.without_tenant { conversation.messages.count })

    self.current_organization = @acme
    assert @alice.message!(conversation, "right door").persisted?
  end

  test "a messager that belongs to a tenant is refused anywhere else, on every way in" do
    with_tenancy(@globex)
    visitor = create_visitor(organization: @acme)
    groupie = create_user(name: "Groupie")

    assert_raises(Chats::TenantError) { visitor.chat_with(@desk) }
    assert_raises(Chats::TenantError) { @desk.message!(visitor, "hello?") }
    assert_raises(Chats::TenantError) { @alice.chat_with(visitor, groupie, title: "Trip") }
    assert_not Chats.can_message?(@desk, visitor)
    assert_not Chats.can_message?(visitor, @desk)

    theirs = @alice.chat_with(@bob)
    assert_raises(Chats::TenantError) { theirs.add_participant!(visitor) }
    assert_raises(Chats::TenantError) { theirs.participant_for(@bob).reseat!(visitor) }
    assert_kind_of Chats::NotAllowedError, Chats::TenantError.new, "one rescue covers both refusals"

    self.current_organization = @acme
    assert_equal @acme, visitor.chat_with(@desk).tenant
    assert Chats.can_message?(@desk, visitor)
  end

  test "a subject that belongs to another tenant is refused; one that belongs to none is not" do
    with_tenancy(@globex)
    listing = create_listing
    listing.define_singleton_method(:chat_tenant) { Organization.find_by!(name: "Acme") }

    assert_raises(Chats::TenantError) { @alice.chat_with(@bob, about: listing) }
    assert_equal @globex, @alice.chat_with(@bob, about: create_listing).tenant
  end

  test "can_message is still asked, inside the tenant, after the boundary" do
    with_tenancy(@acme)
    asked = []
    Chats.config.can_message = lambda { |sender, recipient|
      asked << [sender, recipient]
      false
    }

    assert_raises(Chats::NotAllowedError) { @alice.chat_with(@bob) }
    assert_equal [[@alice, @bob]], asked

    asked.clear
    foreign = create_visitor(organization: @globex)
    assert_not Chats.can_message?(@alice, foreign)
    assert_empty asked, "a pair the boundary refuses is never put to the policy"
  end

  # --- The two blocks ---------------------------------------------------------

  test "with_tenant runs a block as a tenant, and restores what was in force" do
    with_tenancy(@acme)

    in_globex = Chats.with_tenant(@globex) do
      assert_equal @globex, Chats.current_tenant
      Chats.with_tenant(nil) { assert_nil Chats.current_tenant }
      @alice.chat_with(@bob)
    end

    assert_equal @acme, Chats.current_tenant
    assert_equal @globex, in_globex.tenant
    assert_raises(RuntimeError) { Chats.with_tenant(@globex) { raise "boom" } }
    assert_equal @acme, Chats.current_tenant, "restored after an exception too"
  end

  test "without_tenant reads every tenant, and writes into the conversation's own" do
    with_tenancy(@acme)
    in_acme = @alice.chat_with(@bob)
    in_globex = Chats.with_tenant(@globex) { @alice.chat_with(@bob) }

    Chats.without_tenant do
      assert Chats::Tenancy.bypassed?
      assert_nil Chats.current_tenant
      assert_equal [in_acme, in_globex].sort_by(&:id), Chats::Conversation.order(:id).to_a
      message = @alice.message!(in_globex, "from a staff tool")
      assert_equal @globex.id, message.tenant_id
    end

    assert_not Chats::Tenancy.bypassed?
    assert_equal [in_acme], Chats::Conversation.all.to_a
  end

  test "around_tenant wraps every switch, gets the tenant, and must run the work" do
    with_tenancy(@acme)
    seen = []
    Chats.config.around_tenant = lambda { |tenant, work|
      seen << tenant
      work.call
    }

    assert_equal 42, Chats.with_tenant(@globex) { 42 }
    assert_equal [@globex], seen

    Chats.config.around_tenant = ->(_tenant, _work) {}
    error = assert_raises(Chats::ConfigurationError) { Chats.with_tenant(@globex) { 42 } }
    assert_match(/around_tenant must call the work/, error.message)
  end

  # --- Moving rows an install already has -------------------------------------

  test "move_to_tenant! hands a conversation, its messages and its identity to a tenant" do
    legacy = @alice.chat_with(@bob)
    @alice.message!(legacy, "from before tenancy")
    legacy.post_system_message!("a note")
    with_tenancy(@acme)
    assert_empty @alice.chats.to_a

    Chats.without_tenant { legacy.move_to_tenant!(@acme) }

    assert_equal [legacy], @alice.chats.to_a
    assert_equal @acme, legacy.reload.tenant
    assert_equal [@acme.id], legacy.messages.distinct.pluck(:tenant_id)
    assert_equal legacy, @alice.chat_with(@bob), "the thread is the one chat_with finds there now"
    assert_equal 1, @bob.unread_chats_count
  end

  test "the rows are moved BEFORE the resolver is turned on: move_to_tenant! needs the columns, not tenancy" do
    legacy = @alice.chat_with(@bob)
    said = @alice.message!(legacy, "from before tenancy")

    Chats.without_tenant { legacy.move_to_tenant!(@acme) } # a plain yield: tenancy is off

    assert_equal @acme, legacy.reload.tenant
    assert_equal @acme.id, said.reload.tenant_id
    assert_includes legacy.direct_key, "tenant:"

    with_tenancy(@acme)
    assert_equal legacy, @alice.chat_with(@bob)
    assert_equal [legacy], @bob.chats.to_a
    assert_empty(Chats.with_tenant(@globex) { @bob.chats.to_a })
  end

  test "a refused move leaves a caller's own transaction usable" do
    legacy = @alice.chat_with(@bob)
    with_tenancy(@acme)
    @alice.chat_with(@bob)

    Chats::Conversation.transaction do
      Chats.without_tenant { assert_raises(Chats::NotAllowedError) { legacy.move_to_tenant!(@acme) } }
      assert_equal 2, Chats.without_tenant { Chats::Conversation.count }, "still able to query"
    end
  end

  test "move_to_tenant! refuses a move that would collide or cross" do
    legacy = @alice.chat_with(@bob)
    theirs = create_visitor(organization: @globex)
    guest_thread = theirs.chat_with(@desk)
    with_tenancy(@acme)
    @alice.chat_with(@bob) # Acme already has this pair's thread

    Chats.without_tenant do
      assert_raises(Chats::NotAllowedError) { legacy.move_to_tenant!(@acme) }
      assert_raises(Chats::TenantError) { guest_thread.move_to_tenant!(@acme) }
      assert_nil legacy.reload.tenant_id, "nothing was moved"

      guest_thread.move_to_tenant!(@globex)
      assert_equal @globex, guest_thread.reload.tenant
      # The way back is open to everyone: it is the rollback of tenancy.
      assert_nil guest_thread.move_to_tenant!(nil).reload.tenant_id
      assert_not_includes guest_thread.direct_key, "tenant:"

      assert_nil legacy.tap { |thread| thread.move_to_tenant!(@globex) }.move_to_tenant!(nil).reload.tenant
    end
  end

  # --- A reseat, a destroyed account ------------------------------------------

  test "reseat! keeps a direct thread's identity inside its tenant" do
    with_tenancy(@acme)
    visitor = create_visitor(organization: @acme)
    thread = visitor.chat_with(@desk)
    visitor.message!(thread, "before signing up")

    thread.participant_for(visitor).reseat!(@alice, messages: true)

    assert_equal thread, @alice.chat_with(@desk)
    assert_includes thread.reload.direct_key, "tenant:"
    assert_equal [@alice], thread.messages.map(&:sender)
    Chats.with_tenant(@globex) { assert_not_equal thread, @alice.chat_with(@desk) }
  end

  test "reseat! refuses a pair that already has a thread in that tenant, and only there" do
    with_tenancy(@acme)
    visitor = create_visitor(organization: @acme)
    thread = visitor.chat_with(@desk)
    Chats.with_tenant(@globex) { @alice.chat_with(@desk) }

    assert_nothing_raised { thread.participant_for(visitor).reseat!(@alice) }

    other = create_visitor(organization: @acme)
    second = other.chat_with(@desk)
    assert_raises(Chats::NotAllowedError) { second.participant_for(other).reseat!(@alice) }
  end

  test "destroying a messager releases what they wrote in every tenant" do
    with_tenancy(@acme)
    in_acme = @alice.message!(@bob, "acme words")
    in_globex = Chats.with_tenant(@globex) { @alice.message!(@bob, "globex words") }

    @alice.destroy!

    Chats.without_tenant do
      [in_acme, in_globex].each do |message|
        assert_nil message.reload.sender_id
        assert_nil message.sender_type
      end
    end
  end

  # --- Streams and jobs -------------------------------------------------------

  test "the per-messager streams are named per tenant" do
    with_tenancy(@acme)

    assert_equal [@acme, @alice, :chats_badge], Chats.stream_for(@alice, :chats_badge)
    assert_equal [@alice, :chats_badge], Chats.with_tenant(nil) { Chats.stream_for(@alice, :chats_badge) }
  end

  test "a message reaches its own tenant's streams and nobody else's, rendered in jobs that carry the tenant" do
    with_tenancy(@acme)
    conversation = @alice.chat_with(@bob)

    acme_badge = capture_turbo_stream_broadcasts([@acme, @bob, :chats_badge]) do
      assert_no_turbo_stream_broadcasts([@globex, @bob, :chats_badge]) do
        assert_no_turbo_stream_broadcasts([@bob, :chats_badge]) do
          @alice.message!(conversation, "live!")
          # The jobs run where no request is: no resolver answer at all.
          self.current_organization = nil
          perform_enqueued_jobs
        end
      end
    end

    assert_includes acme_badge.find { |stream| stream["action"] == "replace" }.to_html, ">1<"
  end

  test "the bubble, the inbox refresh and the dock update all arrive from jobs run outside any tenant" do
    with_tenancy(@acme)
    conversation = @alice.chat_with(@bob)
    @alice.message!(conversation, "first")
    perform_enqueued_jobs
    Rails.cache.clear

    bubble = capture_turbo_stream_broadcasts([@acme, conversation]) do
      inbox = capture_turbo_stream_broadcasts([@acme, @bob, :chats_inbox]) do
        dock = capture_turbo_stream_broadcasts([@acme, @bob, :chats_dock]) do
          @alice.message!(conversation, "second")
          self.current_organization = nil
          perform_enqueued_jobs
        end
        assert_includes dock.map(&:to_html).join, %(data-conversation-id="#{conversation.id}")
      end
      assert(inbox.any? { |stream| stream["action"] == "refresh" })
    end

    assert_includes bubble.find { |stream| stream["action"] == "append" }.to_html, "second"
  end

  test "a write committed while another tenant is in force is still announced as its own" do
    with_tenancy(@acme)
    conversation = @alice.chat_with(@bob)

    streams = capture_turbo_stream_broadcasts([@acme, @bob, :chats_badge]) do
      Chats::Conversation.transaction do
        @alice.message!(conversation, "committed later")
        self.current_organization = @globex # the commit happens under the wrong resolver answer
      end
      self.current_organization = nil
      perform_enqueued_jobs
    end

    assert(streams.any? { |stream| stream["action"] == "replace" })
  end

  test "a read tells the reader's own tenant's streams" do
    with_tenancy(@acme)
    conversation = @alice.chat_with(@bob)
    @alice.message!(conversation, "read me")
    perform_enqueued_jobs
    Rails.cache.clear

    streams = capture_turbo_stream_broadcasts([@acme, @bob, :chats_badge]) do
      conversation.participant_for(@bob).read!
      self.current_organization = nil
      perform_enqueued_jobs
    end

    assert_includes streams.find { |stream| stream["action"] == "replace" }.to_html, "hidden"
  end

  test "only chats' own broadcasts carry a tenant in turbo's jobs" do
    with_tenancy(@acme)

    Turbo::StreamsChannel.broadcast_replace_later_to(@alice, :host_stream, target: "x", html: "<p>host</p>")
    host_job = enqueued_jobs.last
    assert_not host_job.key?(Chats::Tenancy::JOB_KEY), "a host's own broadcast is not chats' to tag"

    @alice.message!(@bob, "tagged")
    tagged = enqueued_jobs.select { |job| job.key?(Chats::Tenancy::JOB_KEY) }
    assert_operator tagged.size, :>=, 3
    assert_equal [@acme.to_global_id.to_s], tagged.map { |job| job[Chats::Tenancy::JOB_KEY] }.uniq
  end

  # A host job that takes a chats record and reads through it.
  class EchoJob < ActiveJob::Base
    include Chats::TenantJob

    cattr_accessor :seen, default: []

    def perform(message = nil)
      seen << [Chats.current_tenant, message&.conversation&.id]
    end
  end

  class PlainJob < ActiveJob::Base
    cattr_accessor :seen, default: []

    def perform(message)
      seen << [Chats.current_tenant, message.conversation&.id]
    end
  end

  test "Chats::TenantJob carries the tenant from enqueue to perform" do
    with_tenancy(@acme)
    message = @alice.message!(@bob, "carried")
    EchoJob.seen = []
    PlainJob.seen = []

    EchoJob.perform_later(message)
    PlainJob.perform_later(message)
    self.current_organization = nil
    perform_enqueued_jobs(only: [EchoJob, PlainJob])

    assert_equal [[@acme, message.conversation_id]], EchoJob.seen
    # GlobalID finds a record whatever the default scope; everything read
    # THROUGH it is scoped, and there is no tenant in force to read it as.
    assert_equal [[nil, nil]], PlainJob.seen
  end

  test "a TenantJob whose tenant is gone runs with none; one enqueued or run with tenancy off is untouched" do
    with_tenancy(@acme)
    EchoJob.seen = []
    payload = EchoJob.new.serialize
    assert_equal @acme.to_global_id.to_s, payload[Chats::Tenancy::JOB_KEY]

    ActiveJob::Base.execute(payload.merge(Chats::Tenancy::JOB_KEY => "gid://dummy/Organization/0"))
    assert_equal [[nil, nil]], EchoJob.seen

    Chats.config.tenant = nil
    assert_not EchoJob.new.serialize.key?(Chats::Tenancy::JOB_KEY)
    ActiveJob::Base.execute(payload) # carries a tenant, performed where tenancy is off
    EchoJob.perform_now
    assert_equal [[nil, nil]] * 3, EchoJob.seen
  end

  private

  # The schema of an install that never ran `rails g chats:tenancy`, as far
  # as ActiveRecord can tell: the columns are not attributes, are in no
  # column list, and are named in no statement.
  def without_tenant_columns
    models = [Chats::Conversation, Chats::Message]
    models.each do |model|
      model.ignored_columns = Chats::Tenancy::COLUMNS
      model.reset_column_information
    end
    yield
  ensure
    models.each do |model|
      model.ignored_columns = []
      model.reset_column_information
    end
  end
end
