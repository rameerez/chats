# frozen_string_literal: true

require "test_helper"

# The row-level security the README shows, applied for real (PostgreSQL
# only; the other adapters skip). The policies are the README's, word for
# word but for the setting's name, and the session runs as a role that is
# not a superuser and does not own the tables, because those two bypass
# every policy.
#
# What it proves: the gem's own writes satisfy the policies (a conversation
# is inserted already stamped, its messages too, and the seats and
# reactions hang off rows the policy lets through), its broadcasts render
# under them, and with the application's scope switched OFF
# (`Chats.without_tenant`) the database still returns one tenant's rows.
class TenancyRlsTest < ActiveSupport::TestCase
  ROLE = "chats_rls_probe"
  SETTING = "chats.tenant_id"
  TENANT = "NULLIF(current_setting('#{SETTING}', true), '')::bigint".freeze
  OWN_ROW = "tenant_type = 'Organization' AND tenant_id = #{TENANT}".freeze
  POLICIES = {
    chats_conversations: OWN_ROW,
    chats_messages: OWN_ROW,
    chats_participants: "EXISTS (SELECT 1 FROM chats_conversations c WHERE c.id = chats_participants.conversation_id " \
                        "AND c.tenant_type = 'Organization' AND c.tenant_id = #{TENANT})",
    chats_reactions: "EXISTS (SELECT 1 FROM chats_messages m WHERE m.id = chats_reactions.message_id " \
                     "AND m.tenant_type = 'Organization' AND m.tenant_id = #{TENANT})"
  }.freeze

  setup do
    skip "row-level security is PostgreSQL's" unless connection.adapter_name.match?(/\Apostg/i)

    @acme = create_organization(name: "Acme")
    @globex = create_organization(name: "Globex")
    @alice = create_user(name: "Alice")
    @desk = create_desk(name: "Support")

    with_tenancy(nil)
    # What a host with RLS sets: becoming a tenant sets the variable its
    # policies compare. Session-wide here, restored on the way out.
    Chats.config.around_tenant = lambda { |tenant, work|
      previous = connection.select_value("SELECT current_setting('#{SETTING}', true)")
      tenant_setting!(tenant&.id)
      begin
        work.call
      ensure
        tenant_setting!(previous)
      end
    }

    secure_the_tables
  end

  teardown do
    next unless connection.adapter_name.match?(/\Apostg/i)

    connection.execute("RESET ROLE")
    tenant_setting!(nil)
  end

  test "each tenant writes, lists, reads and reacts under the policies, and sees only its own rows" do
    in_acme = Chats.with_tenant(@acme) { converse("Acme") }
    in_globex = Chats.with_tenant(@globex) { converse("Globex") }

    assert_not_equal in_acme, in_globex, "the same pair, a thread per tenant"

    Chats.with_tenant(@acme) do
      assert_equal [in_acme], @alice.chats.to_a
      assert_equal ["hello from Acme", "on it, Acme"], in_acme.messages.oldest_first.map(&:body)
      assert_equal 0, @alice.unread_chats_count
      assert_equal 1, Chats::Inbox.for(@alice).rows.size
    end
  end

  test "with the application's scope off, the database still answers with one tenant's rows" do
    Chats.with_tenant(@acme) { converse("Acme") }
    Chats.with_tenant(@globex) { converse("Globex") }

    Chats.with_tenant(@globex) do
      Chats.without_tenant do
        assert_equal [@globex.id], Chats::Conversation.distinct.pluck(:tenant_id)
        assert_equal [@globex.id], Chats::Message.distinct.pluck(:tenant_id)
        assert_equal 2, Chats::Participant.count
        assert_equal 1, Chats::Reaction.count
      end
    end

    Chats.without_tenant do # no tenant set at all: nothing
      assert_equal 0, Chats::Conversation.count
      assert_equal 0, Chats::Message.count
      assert_equal 0, Chats::Participant.count
      assert_equal 0, Chats::Reaction.count
    end
  end

  test "a row for another tenant can't be written, whatever the application says" do
    conversation = Chats.with_tenant(@acme) { converse("Acme") }

    Chats.with_tenant(@globex) do
      Chats.without_tenant do
        error = assert_raises(ActiveRecord::StatementInvalid) do
          Chats::Message.transaction(requires_new: true) do
            Chats::Message.insert_all!([{ conversation_id: conversation.id, kind: "system", body: "forged",
                                          tenant_type: "Organization", tenant_id: @acme.id }])
          end
        end
        assert_match(/row-level security/, error.message)
      end
    end
  end

  test "a read-only policy on the parents opens no write to seats or reactions" do
    conversation = Chats.with_tenant(@acme) { converse("Acme") }
    message = Chats.with_tenant(@acme) { conversation.messages.first }
    # What a host adds for a staff view across organizations: every
    # conversation and message readable, none writable.
    connection.execute("RESET ROLE")
    %w[chats_conversations chats_messages].each do |table|
      connection.execute("CREATE POLICY #{table}_staff ON #{table} FOR SELECT USING (true)")
    end
    connection.execute("SET LOCAL ROLE #{ROLE}")

    Chats.with_tenant(@globex) do
      Chats.without_tenant do
        assert_equal conversation, Chats::Conversation.find(conversation.id), "readable, as the host meant"

        seat = { conversation_id: conversation.id, messager_type: "User", messager_id: create_user.id }
        reaction = { message_id: message.id, reactor_type: "User", reactor_id: @alice.id, emoji: "🎉" }
        { Chats::Participant => seat, Chats::Reaction => reaction }.each do |model, row|
          error = assert_raises(ActiveRecord::StatementInvalid) do
            model.transaction(requires_new: true) { model.insert_all!([row]) }
          end
          assert_match(/row-level security/, error.message)
        end
      end
    end
  end

  test "the broadcasts render under the policies, from jobs that carry the tenant" do
    conversation = Chats.with_tenant(@acme) { @alice.chat_with(@desk) }

    streams = capture_turbo_stream_broadcasts([@acme, @alice, :chats_badge]) do
      bubble = capture_turbo_stream_broadcasts([@acme, conversation]) do
        Chats.with_tenant(@acme) { @desk.message!(conversation, "rendered under RLS") }
        perform_enqueued_jobs # no tenant in force here: each job brings its own
      end
      assert_includes bubble.find { |stream| stream["action"] == "append" }.to_html, "rendered under RLS"
    end

    assert_includes streams.find { |stream| stream["action"] == "replace" }.to_html, ">1<"
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def tenant_setting!(id)
    connection.execute("SELECT set_config('#{SETTING}', #{connection.quote(id.to_s)}, false)")
  end

  # One conversation's worth of everything the gem writes.
  def converse(name)
    conversation = @alice.chat_with(@desk)
    @alice.message!(conversation, "hello from #{name}")
    answer = @desk.message!(conversation, "on it, #{name}")
    Chats::Reaction.toggle!(message: answer, reactor: @alice, emoji: "👍")
    conversation.participant_for(@alice).read!
    conversation
  end

  # Inside the test's transaction, so all of it is rolled back: a role that
  # policies apply to, the README's policies, and the session moved to that
  # role.
  def secure_the_tables
    connection.execute("CREATE ROLE #{ROLE} NOLOGIN")
    connection.execute("GRANT ALL ON ALL TABLES IN SCHEMA public TO #{ROLE}")
    connection.execute("GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO #{ROLE}")

    POLICIES.each do |table, rule|
      connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      connection.execute("CREATE POLICY #{table}_tenant ON #{table} USING (#{rule}) WITH CHECK (#{rule})")
    end

    connection.execute("SET LOCAL ROLE #{ROLE}")
  end
end
