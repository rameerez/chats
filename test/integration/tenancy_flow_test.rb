# frozen_string_literal: true

require "test_helper"

# Multi-tenancy through the full request cycle. Alice is ONE user who is a
# customer of two organizations; which one a request is "in" is whatever
# `config.tenant` answers (here: the test's `current_organization`, the way
# a host's resolver reads `Current.organization` or the subdomain).
#
# Every engine endpoint must behave, from inside Acme, as if Globex's
# conversations did not exist: not listed, not counted, and a plain 404 by id.
class TenancyFlowTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier

  setup do
    @acme = create_organization(name: "Acme")
    @globex = create_organization(name: "Globex")
    @alice = create_user(name: "Alice")
    @bob = create_user(name: "Bob")
    with_tenancy(@acme)

    @in_acme = @bob.message!(@alice, "your Acme order").conversation
    @in_globex = Chats.with_tenant(@globex) { @bob.message!(@alice, "your Globex invoice").conversation }
    login_as @alice
  end

  test "the inbox lists the tenant's conversations and no other's" do
    get "/messages"

    assert_response :success
    assert_includes response.body, "your Acme order"
    assert_not_includes response.body, "your Globex invoice"
    assert_not_includes response.body, "/messages/#{@in_globex.id}"

    self.current_organization = @globex
    get "/messages"
    assert_includes response.body, "your Globex invoice"
    assert_not_includes response.body, "your Acme order"
  end

  test "another tenant's conversation is a plain 404 on every endpoint, exactly like one that doesn't exist" do
    foreign = @in_globex.id
    message = Chats.with_tenant(@globex) { @in_globex.messages.first }

    get "/messages/#{foreign}"
    assert_response :not_found
    get "/messages/#{foreign}/refresh", params: { since: 0 }
    assert_response :not_found
    post "/messages/#{foreign}/read"
    assert_response :not_found
    post "/messages/#{foreign}/typing"
    assert_response :not_found
    post "/messages/#{foreign}/messages", params: { message: { body: "across the wall" } }
    assert_response :not_found
    post "/messages/#{foreign}/messages/#{message.id}/reactions", params: { emoji: "👍" }
    assert_response :not_found

    Chats.without_tenant do
      assert_equal ["your Globex invoice"], @in_globex.messages.pluck(:body)
      assert_equal 1, @in_globex.unread_count_for(@alice), "nothing was read from the other side of it"
    end
  end

  test "the same conversation opens, reads and takes a message from inside its own tenant" do
    get "/messages/#{@in_acme.id}"
    assert_response :success
    assert_includes response.body, "your Acme order"

    post "/messages/#{@in_acme.id}/messages", params: { message: { body: "thanks" } }, as: :turbo_stream
    assert_response :success

    sent = @in_acme.messages.recent_first.first
    assert_equal "thanks", sent.body
    assert_equal ["Organization", @acme.id], [sent.tenant_type, sent.tenant_id]
    assert_equal 0, @in_acme.unread_count_for(@alice)
  end

  test "the badge endpoint and the dock count the tenant's unread only" do
    get "/messages/badge"
    assert_response :success
    assert_includes response.body, ">1<"

    Chats.with_tenant(@globex) { 2.times { |i| create_user(name: "G#{i}").message!(@alice, "more Globex") } }
    get "/messages/badge"
    assert_includes response.body, ">1<", "three unread conversations elsewhere are somebody else's count"

    get "/messages/dock"
    assert_response :success
    assert_includes response.body, "your Acme order"
    assert_not_includes response.body, "more Globex"
  end

  test "the pages subscribe to the tenant's streams, not to the messager's bare ones" do
    get "/messages"

    assert_includes response.body, signed_stream(@acme, @alice, :chats_inbox)
    assert_not_includes response.body, signed_stream(@alice, :chats_inbox)
    assert_not_includes response.body, signed_stream(@globex, @alice, :chats_inbox)

    get "/"
    assert_includes response.body, signed_stream(@acme, @alice, :chats_dock)
  end

  test "the Message button opens the pair's conversation in the tenant the request is in" do
    carol = create_user(name: "Carol")
    Chats.with_tenant(@globex) { @alice.chat_with(carol) }

    post "/messages", params: { recipient_sgid: carol.to_sgid(for: :chats_recipient).to_s }

    opened = Chats::Conversation.direct_between(@alice, carol)
    assert_redirected_to "/messages/#{opened.id}"
    assert_equal @acme, opened.tenant
    assert_equal(2, Chats.without_tenant do
      Chats::Conversation.where(kind: "direct").count do |c|
        c.participant?(carol)
      end
    end)
  end

  test "the Message button to someone who belongs to another tenant is refused like any policy refusal" do
    theirs = create_visitor(organization: @globex)

    assert_no_difference -> { Chats.without_tenant { Chats::Conversation.count } } do
      post "/messages", params: { recipient_sgid: theirs.to_sgid(for: :chats_recipient).to_s }
    end

    assert_redirected_to "/messages/"
    assert_equal I18n.t("chats.flashes.not_allowed"), flash[:alert]
  end

  test "a send into a conversation whose tenant is no longer the request's is refused by the model, not sent" do
    # The lookup found it (a host scope that reaches across, a stale record):
    # the write is still the tenant's to refuse.
    self.current_organization = @globex
    message = @in_acme.messages.new(sender: @alice, body: "wrong door")

    assert_not message.save
    assert_equal ["This conversation belongs to another workspace."], message.errors[:base]
  end

  private

  def signed_stream(*streamables)
    Turbo::StreamsChannel.signed_stream_name(streamables)
  end
end
