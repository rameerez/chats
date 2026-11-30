# frozen_string_literal: true

require "test_helper"

# The tenant boundary in the gem's own code, with no row-level security
# under it (SQLite): what holds when a record loaded as one tenant is used
# as another, and when a conversation changes tenant.
class TenancyBoundaryTest < ActiveSupport::TestCase
  setup do
    Chats::Tenancy.uninstall!
    Chats.config.tenant = nil
    @acme = create_organization(name: "Acme")
    @globex = create_organization(name: "Globex")
    @alice = create_user(name: "Alice")
    @bob = create_user(name: "Bob")
    with_tenancy(@acme)
    @conversation = @alice.chat_with(@bob)
    @message = @alice.message!(@conversation, "acme words")
  end

  # --- A conversation that changes tenant leaves its old subscribers behind ---

  test "a conversation's stream is its tenant's: a move changes the stream and the signed token" do
    old_stream = Chats.stream_for(@conversation)
    old_token = Turbo::StreamsChannel.signed_stream_name(old_stream)
    assert_equal [@acme, @conversation], old_stream

    Chats.without_tenant { @conversation.move_to_tenant!(@globex) }

    assert_equal [@globex, @conversation], Chats.stream_for(@conversation)
    assert_not_equal old_token, Turbo::StreamsChannel.signed_stream_name(Chats.stream_for(@conversation))
  end

  test "after a move, the old tenant's subscription receives nothing the new tenant says" do
    perform_enqueued_jobs
    Chats.without_tenant { @conversation.move_to_tenant!(@globex) }

    in_globex = capture_turbo_stream_broadcasts([@globex, @conversation]) do
      to_acme = capture_turbo_stream_broadcasts([@acme, @conversation]) do
        bare = capture_turbo_stream_broadcasts(@conversation) do
          Chats.with_tenant(@globex) do
            said = @bob.message!(@conversation, "globex only")
            said.edit!("globex only, edited")
            @conversation.participant_for(@alice).read!
            @conversation.typing!(by: @bob)
          end
          perform_enqueued_jobs
        end
        assert_empty bare
      end
      assert_empty to_acme
    end

    assert_equal %w[append chats_typing replace replace], in_globex.map { |stream| stream["action"] }.sort
  end

  test "without tenancy a conversation's stream is the one it always was" do
    Chats.config.tenant = nil

    assert_equal [@conversation], Chats.stream_for(@conversation)
  end

  # --- Every write is the record's own tenant's -------------------------------

  test "a message of one tenant is not edited, deleted, destroyed or saved as another" do
    Chats.with_tenant(@globex) do
      assert_raises(Chats::TenantError) { @message.edit!("changed") }
      assert_raises(Chats::TenantError) { @message.soft_delete! }
      assert_raises(Chats::TenantError) { @message.destroy! }
      assert_raises(Chats::TenantError) { @message.update!(body: "changed") }
      assert_raises(Chats::TenantError) { @message.reload.remove_reported_field!(:body) }
    end

    assert_equal "acme words", @message.reload.body
    assert_not @message.deleted?
    assert_equal "edited at home", @message.tap { |message| message.edit!("edited at home") }.reload.body
  end

  test "a refused delete purges no attachment" do
    with_files = @alice.message!(@conversation, "with a photo", files: [png_upload])

    Chats.with_tenant(@globex) do
      assert_no_enqueued_jobs(only: ActiveStorage::PurgeJob) do
        assert_raises(Chats::TenantError) { with_files.soft_delete! }
      end
    end

    assert with_files.reload.files.attached?
  end

  test "a conversation of one tenant is not retitled, destroyed or re-pointed as another" do
    group = @alice.chat_with(@bob, create_user(name: "Carol"), title: "Trip")

    Chats.with_tenant(@globex) do
      assert_raises(Chats::TenantError) { group.update!(title: "Hijacked") }
      assert_raises(Chats::TenantError) { group.reload.remove_reported_field!(:title) }
      assert_raises(Chats::TenantError) { group.destroy! }
      assert_raises(Chats::TenantError) { @conversation.recompute_last_message! }
      assert_raises(Chats::TenantError) { @conversation.reindex_direct_key! }
      assert_raises(Chats::TenantError) { @conversation.register_last_message!(@message) }
    end

    assert_equal "Trip", group.reload.title
    assert_equal @message, @conversation.reload.last_message
  end

  test "a seat of one tenant is not read, muted, left or joined as another" do
    group = @alice.chat_with(@bob, create_user(name: "Carol"), title: "Trip")
    @bob.message!(group, "unread")
    seat = group.participant_for(@alice)

    Chats.with_tenant(@globex) do
      assert_raises(Chats::TenantError) { seat.read! }
      assert_raises(Chats::TenantError) { seat.mute! }
      assert_raises(Chats::TenantError) { seat.leave! }
      assert_raises(Chats::TenantError) { seat.mark_notified! }
    end

    seat.reload
    assert_nil seat.last_read_at
    assert_not seat.muted?
    assert seat.active?
  end

  test "a reaction is not added to, or taken back from, another tenant's message" do
    mine = Chats::Reaction.toggle!(message: @message, reactor: @bob, emoji: "👍")

    Chats.with_tenant(@globex) do
      assert_raises(Chats::TenantError) { Chats::Reaction.toggle!(message: @message, reactor: @alice, emoji: "🎉") }
      assert_raises(Chats::TenantError) { mine.destroy! }
    end

    assert_equal [mine], @message.reactions.reload.to_a
  end

  # --- ...judged by the row as it is now, not by a stale instance ---------------

  test "an instance loaded before its conversation moved does not write the tenant it moved to" do
    stale = Chats::Message.find(@message.id)
    stale_conversation = stale.conversation
    stale_seat = stale_conversation.participant_for(@alice)
    stale_reaction = Chats::Reaction.toggle!(message: stale, reactor: @bob, emoji: "👍")
    Chats.without_tenant { Chats::Conversation.find(stale.conversation_id).move_to_tenant!(@globex) }

    # Acme is in force, and every one of these instances still says "Acme".
    assert_raises(Chats::TenantError) { stale.edit!("written by Acme after move") }
    assert_raises(Chats::TenantError) { Chats::Message.instantiate(stale.attributes_before_type_cast).soft_delete! }
    assert_raises(Chats::TenantError) { stale_conversation.update!(title: "Acme's") }
    assert_raises(Chats::TenantError) { stale_conversation.recompute_last_message! }
    assert_raises(Chats::TenantError) { stale_conversation.reindex_direct_key! }
    assert_raises(Chats::TenantError) { stale_seat.read! }
    assert_raises(Chats::TenantError) { stale_seat.reseat!(create_user(name: "Dave"), messages: true) }
    assert_raises(Chats::TenantError) { stale_conversation.add_participant!(create_user(name: "Eve")) }
    assert_raises(Chats::TenantError) { stale_reaction.destroy! }
    assert_raises(Chats::TenantError) { Chats::Reaction.toggle!(message: stale, reactor: @alice, emoji: "🎉") }
    assert_raises(Chats::TenantError) { @alice.message!(stale_conversation, "into Globex, as Acme") }

    Chats.with_tenant(@globex) do
      moved = Chats::Message.find(@message.id)
      assert_equal "acme words", moved.body
      assert_equal ["acme words"], moved.conversation.messages.map(&:body)
      assert_equal 2, moved.conversation.participants.count
      assert_equal 1, moved.reactions.count
    end
  end

  test "the guard reads the row once per guarded write, and nothing at all without a resolver" do
    # The guard's own read: the two tenant columns of one row, and nothing else.
    reads = ->(statements) { statements.grep(/\ASELECT \S+tenant_type\S+ \S+tenant_id\S+ FROM/i) }

    assert_equal 1, reads.call(capture_sql { @message.edit!("edited") }).size
    assert_equal 1, reads.call(capture_sql { Chats::Tenancy.guard!(@conversation) }).size
    assert_empty reads.call(capture_sql { Chats.without_tenant { Chats::Tenancy.guard!(@conversation) } })

    Chats.config.tenant = nil
    assert_empty(capture_sql { Chats::Tenancy.guard!(@conversation) })
    statements = capture_sql do
      @message.edit!("edited again")
      @alice.message!(@conversation, "more")
      @conversation.participant_for(@bob).read!
    end
    assert_empty reads.call(statements)
  end

  # --- Membership changes are the conversation's tenant's ---------------------

  test "nobody is added to a conversation of another tenant, not even a global user" do
    group = @alice.chat_with(@bob, create_user(name: "Carol"), title: "Trip")
    dave = create_user(name: "Dave")

    Chats.with_tenant(@globex) { assert_raises(Chats::TenantError) { group.add_participant!(dave) } }

    assert_not group.participant?(dave)
    assert group.add_participant!(dave).persisted?, "from inside its own tenant it still works"
  end

  test "a seat of another tenant's conversation is not handed over, and none of its messages move" do
    dave = create_user(name: "Dave")
    seat = @conversation.participant_for(@alice)

    Chats.with_tenant(@globex) do
      assert_raises(Chats::TenantError) { seat.reseat!(dave, messages: true) }
      assert_raises(Chats::TenantError) { seat.reseat!(dave) }
    end

    assert_equal @alice, seat.reload.messager
    assert_equal @alice, @message.reload.sender
    assert_equal @conversation, Chats::Conversation.direct_between(@alice, @bob), "its identity is untouched"
  end

  test "destroying an account that has seats in several tenants still works from any of them" do
    Chats.with_tenant(@globex) { @alice.chat_with(@bob) }

    assert_difference -> { Chats::Participant.count }, -2 do
      @alice.destroy!
    end
  end

  # --- A job never uses a record that left its tenant -------------------------

  class ReadJob < ActiveJob::Base
    include Chats::TenantJob

    cattr_accessor :read, default: []

    def perform(message, _options = {})
      read << message.body
    end
  end

  class DiscardingJob < ReadJob
    discard_on Chats::TenantError
  end

  test "a TenantJob whose argument moved to another tenant raises before perform; nothing is read" do
    ReadJob.read = []
    ReadJob.perform_later(@message)
    ReadJob.perform_later("plain", { nested: [@message] })
    Chats.without_tenant { @conversation.move_to_tenant!(@globex) }
    Chats.with_tenant(@globex) { @message.reload.edit!("globex's revision") }

    2.times do
      assert_raises(Chats::TenantError) { perform_enqueued_jobs(only: ReadJob) }
    end
    assert_empty ReadJob.read

    DiscardingJob.perform_later(@message)
    assert_nothing_raised { perform_enqueued_jobs(only: DiscardingJob) }
    assert_empty ReadJob.read, "discard_on Chats::TenantError is the host's choice"
  end

  test "a TenantJob whose argument is still its tenant's runs as before" do
    ReadJob.read = []
    ReadJob.perform_later(@message)
    self.current_organization = nil

    perform_enqueued_jobs(only: ReadJob)

    assert_equal ["acme words"], ReadJob.read
  end

  test "a broadcast enqueued before a move is skipped, not sent to the tenant the conversation left" do
    perform_enqueued_jobs
    said = @bob.message!(@conversation, "queued in acme")
    Chats.without_tenant { @conversation.move_to_tenant!(@globex) }

    [[@acme, @conversation], [@globex, @conversation]].each do |stream|
      assert_empty(capture_turbo_stream_broadcasts(stream) { assert_nothing_raised { perform_enqueued_jobs } })
    end
    assert_equal(@globex.id, Chats.without_tenant { said.reload.tenant_id })
  end

  # --- A tenant-bound subject stays where it is --------------------------------

  test "a conversation about one tenant's subject is not moved to another" do
    listing = create_listing(title: "Acme-only ticket")
    acme = @acme
    listing.define_singleton_method(:chat_tenant) { acme }
    about = @alice.chat_with(@bob, about: listing)
    about.association(:subject).target = listing

    Chats.without_tenant do
      assert_raises(Chats::TenantError) { about.move_to_tenant!(@globex) }
      assert_equal @acme.id, about.reload.tenant_id

      about.association(:subject).target = listing
      assert_nothing_raised { about.move_to_tenant!(@acme) }
    end
  end

  test "a conversation about a subject that belongs to no tenant moves" do
    about = @alice.chat_with(@bob, about: create_listing)

    Chats.without_tenant { about.move_to_tenant!(@globex) }

    assert_equal @globex, about.reload.tenant
  end
end

# The thread page subscribes to the stream its conversation broadcasts to.
class TenancyBoundaryFlowTest < ActionDispatch::IntegrationTest
  test "the thread subscribes to its tenant's conversation stream, and to the bare one without tenancy" do
    alice = create_user(name: "Alice")
    bare = alice.message!(create_user(name: "Bob"), "hola").conversation
    login_as alice

    get "/messages/#{bare.id}"
    assert_includes response.body, Turbo::StreamsChannel.signed_stream_name([bare])

    acme = create_organization(name: "Acme")
    with_tenancy(acme)
    tenanted = alice.message!(create_user(name: "Carol"), "hola").conversation

    get "/messages/#{tenanted.id}"
    assert_includes response.body, Turbo::StreamsChannel.signed_stream_name([acme, tenanted])
    assert_not_includes response.body, Turbo::StreamsChannel.signed_stream_name([tenanted])
  end
end
