# frozen_string_literal: true

require "test_helper"

module Chats
  # `message!` and `post_system_message!` take what a product gem or an
  # importer used to go around them for (`conversation.messages.create!`):
  # `metadata:`, the host's own bag on the message, and `at:`, when it was
  # said.
  class MessageProvenanceTest < ActiveSupport::TestCase
    setup do
      @alice = create_user(name: "Alice")
      @bob = create_user(name: "Bob")
      @conversation = conversation_between(@alice, @bob)
    end

    test "message! stores metadata, to a messager and into a conversation" do
      provenance = { "support_desk" => { "via" => "email", "external_id" => "<CAF@mail.example>" } }

      direct = @alice.message!(@bob, "hola", metadata: provenance)
      symbols = @alice.message!(@conversation, "hola", metadata: { via: :widget, draft: { model: "x" } })

      assert_equal provenance, direct.reload.metadata
      assert_equal({ "via" => "widget", "draft" => { "model" => "x" } }, symbols.reload.metadata)
      assert_equal([direct], Chats::Message.where(id: [direct.id, symbols.id])
                                           .select { |message| message.metadata.dig("support_desk", "external_id") })
    end

    test "metadata stays an empty Hash when nobody gives one, and rides beside every other argument" do
      plain = @alice.message!(@bob, "hola")
      full = @alice.message!(@bob, "hola", reply_to: plain, author: @bob, metadata: { "n" => 1 },
                                           action: { label: "Open", url: "/x" }, files: [png_upload])

      assert_equal({}, plain.reload.metadata)
      assert_equal({}, @alice.message!(@bob, "hola", metadata: nil).metadata)
      assert_equal({ "n" => 1 }, full.reload.metadata)
      assert_equal plain, full.reply_to
      assert_equal @bob, full.author
      assert full.action?
      assert full.files.attached?
    end

    test "post_system_message! takes metadata and at too" do
      at = 3.days.ago.change(usec: 0)

      note = @conversation.post_system_message!("Ticket opened", metadata: { "event" => "opened" }, at: at,
                                                                 action: { label: "See it", url: "/t/1" })

      assert note.system?
      assert_equal({ "event" => "opened" }, note.reload.metadata)
      assert_equal at, note.created_at
      assert note.action?
      assert_equal({}, @conversation.post_system_message!("plain").metadata)
    end

    test "at: is when it was said (created_at); updated_at stays when it was written down" do
      at = 2.days.ago.change(usec: 0)

      message = @alice.message!(@bob, "from the archive", at: at)
      note = message.conversation.post_system_message!("imported", at: at)

      assert_equal at, message.reload.created_at
      assert_in_delta Time.current, message.updated_at, 5, "what an open thread's catch-up asks for"
      assert_in_delta Time.current, note.reload.updated_at, 5
      assert_not message.edited?
      assert_in_delta Time.current, @alice.message!(@bob, "now", at: nil).created_at, 5
    end

    test "history brought in out of order reads in the order it was said" do
      @alice.message!(@conversation, "third", at: 1.hour.ago)
      @bob.message!(@conversation, "first", at: 3.hours.ago)
      @alice.message!(@conversation, "second", at: 2.hours.ago)

      assert_equal %w[first second third], @conversation.messages.oldest_first.map(&:body)
      assert_equal 3, @conversation.reload.messages_count
    end

    test "a message written into the past never becomes the last message unless it is the newest" do
      newest = @alice.message!(@conversation, "said today")

      # @conversation was loaded before "said today": a stale record decides nothing.
      @bob.message!(@conversation, "said last week", at: 1.week.ago)

      assert_equal newest, @conversation.reload.last_message
      assert_equal newest.created_at.to_i, @conversation.last_message_at.to_i
      assert_equal "said today", Chats::Inbox.for(@alice).rows.first.last_message.body

      later = @bob.message!(@conversation, "said in a moment", at: 1.minute.from_now)
      assert_equal later, @conversation.reload.last_message
    end

    test "the first message of a conversation is its last, whenever it was said" do
      old = @alice.message!(@conversation, "the only one", at: 1.year.ago)

      assert_equal old, @conversation.reload.last_message
      assert_equal old.created_at, @conversation.last_message_at
    end

    test "a message written into the past is unread only for a horizon older still" do
      @alice.message!(@conversation, "seen")
      seat = @conversation.participant_for(@bob)
      seat.read!

      @alice.message!(@conversation, "imported, older than the read", at: 1.day.ago)
      assert_equal 0, seat.unread_count

      never_read = @conversation.participant_for(@alice)
      @bob.message!(@conversation, "imported for someone who never read", at: 1.day.ago)
      assert_equal 1, never_read.unread_count
    end

    test "a backdated message is still validated, broadcast and announced like any other" do
      created = capture_chats_events(:message_created) do
        streams = capture_turbo_stream_broadcasts(@conversation) do
          perform_enqueued_jobs { @alice.message!(@conversation, "imported", at: 1.day.ago, metadata: { "n" => 1 }) }
        end
        assert_includes streams.find { |stream| stream["action"] == "append" }.to_html, "imported"
      end

      assert_equal ["imported"], created.map(&:body)
      assert_raises(ActiveRecord::RecordInvalid) { @alice.message!(@conversation, "", at: 1.day.ago) }
      assert_raises(ActiveRecord::RecordInvalid) do
        create_user(name: "Stranger").message!(@conversation, "not mine", metadata: { "n" => 1 })
      end
    end
  end
end
