# frozen_string_literal: true

require "test_helper"

# A guest (the dummy's Visitor: not `config.messager_class`, no name, no
# avatar, headless) on every screen that shows a participant: the inbox row,
# the thread and its bubbles, the dock's list and window. Seen from the
# other side's seat — a user, and a desk — because the guest itself never
# signs in to the engine: it talks through the host's own endpoint.
class GuestMessagerIntegrationTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier

  setup do
    @visitor = create_visitor
    @alice = create_user(name: "Alice")
    @conversation = @visitor.chat_with(@alice)
    @visitor.message!(@conversation, "Hi from the widget")
    @name = "Visitor #{@visitor.id}"
  end

  test "the inbox row names a guest by its fallback and draws initials for its avatar" do
    login_as @alice

    get "/messages"

    assert_response :success
    row = css_select("li.chats-row").first
    assert_includes row.text, @name
    assert_includes row.text, "Hi from the widget"
    assert_equal "V#{@visitor.id.to_s[0]}", row.css(".chats-avatar--initials").first.text.strip
    assert_empty row.css("img"), "no avatar method: never a broken image"
  end

  test "the thread opens, names the guest as plain text, and aligns its bubbles by its own key" do
    login_as @alice

    get "/messages/#{@conversation.id}"

    assert_response :success
    assert_select ".chats-thread__header", text: /#{@name}/
    assert_select ".chats-thread__header a[href]", text: /#{@name}/, count: 0
    assert_select %([data-sender-key="#{Chats.messager_key(@visitor)}"]), text: /Hi from the widget/
    assert_equal 0, @conversation.unread_count_for(@alice), "opening it read it"
  end

  test "a guest with an email is named by it, on the row and in the thread" do
    @visitor.update!(email: "ana@example.com")
    login_as @alice

    get "/messages"
    assert_includes css_select("li.chats-row").first.text, "ana@example.com"

    get "/messages/#{@conversation.id}"
    assert_select ".chats-thread__header", text: /ana@example\.com/
  end

  test "a desk's stacked inbox and thread show a guest too" do
    desk = create_desk(name: "Support")
    thread = @visitor.message!(desk, "Is anyone there?").conversation
    login_as desk

    get "/messages"
    assert_response :success
    assert_includes response.body, @name
    assert_includes response.body, "Is anyone there?"

    get "/messages/#{thread.id}"
    assert_response :success
    assert_select %([data-sender-key="#{Chats.messager_key(@visitor)}"])
  end

  test "the dock lists a guest's conversation and opens its window" do
    login_as @alice

    get "/messages/dock"
    assert_response :success
    assert_includes response.body, @name

    get "/messages/#{@conversation.id}", params: { window: 1 },
                                         headers: { "Turbo-Frame" => dom_id(@conversation, :dock_window) }
    assert_response :success
    assert_includes response.body, @name
  end

  test "a group with a guest names it among the members and signs its bubbles" do
    bob = create_user(name: "Bob")
    group = @alice.chat_with(@visitor, bob, title: nil)
    @visitor.message!(group, "hello all")
    login_as bob

    get "/messages/#{group.id}"

    assert_response :success
    assert_select ".chats-message__sender", text: /#{@name}/
    assert_includes group.title_for(bob), @name
  end

  test "the user's answer reaches the guest's unread count, and the guest's read is its own" do
    login_as @alice

    post "/messages/#{@conversation.id}/messages", params: { message: { body: "Hello visitor" } }, as: :turbo_stream

    assert_response :success
    assert_equal 1, @visitor.unread_chats_count
    @conversation.participant_for(@visitor).read!
    assert_equal 0, @visitor.unread_chats_count
  end

  test "a thread whose guest was deleted still opens, shows what it said, and takes no reply" do
    @visitor.destroy!
    login_as @alice

    get "/messages"
    assert_response :success
    assert_includes response.body, "Hi from the widget"

    get "/messages/#{@conversation.id}"
    assert_response :success
    assert_includes response.body, "Hi from the widget"

    post "/messages/#{@conversation.id}/messages", params: { message: { body: "still there?" } }, as: :turbo_stream
    assert_response :unprocessable_entity
  end

  test "the Message button to a guest works like to anyone" do
    other = create_visitor(email: "new@example.com")
    login_as @alice

    post "/messages", params: { recipient_sgid: other.to_sgid(for: :chats_recipient).to_s }

    conversation = Chats::Conversation.direct_between(@alice, other)
    assert_redirected_to "/messages/#{conversation.id}"
  end

  # --- The engine's typing endpoint goes through Conversation#typing! --------

  test "the engine's typing ping is the same entry point: a second one right away is not a second broadcast" do
    login_as @alice

    streams = capture_turbo_stream_broadcasts(@conversation) do
      2.times do
        post "/messages/#{@conversation.id}/typing"
        assert_response :no_content
      end
    end

    assert_equal(1, streams.count { |stream| stream["action"] == "chats_typing" })
  end
end
