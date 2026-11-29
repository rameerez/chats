# frozen_string_literal: true

require "test_helper"

module Chats
  # A GUEST: a messager whose class is not `config.messager_class` — the
  # visitor of a chat widget, who has no account, no name unless they leave
  # one, no avatar, and no chats screen of their own. The dummy's Visitor is
  # `acts_as_messager notifications: false, blockable: false, streams: false`.
  #
  # The contract this file pins down: such a class converses like any other,
  # everything the gem shows of it has a fallback, the gem broadcasts
  # nothing to streams it doesn't have, its read horizon and its typing live
  # in the gem, and when it signs up (or is deleted) its history goes where
  # the host says.
  class GuestMessagerTest < ActiveSupport::TestCase
    include ActionView::RecordIdentifier

    setup do
      @visitor = create_visitor
      @desk = create_desk(name: "Support")
      @alice = create_user(name: "Alice")
      @thread = @visitor.chat_with(@desk)
    end

    # --- Conversing ----------------------------------------------------------

    test "a class that is not config.messager_class converses like any other" do
      assert_equal "User", Chats.config.messager_class
      assert Chats.messager_class?(Visitor)

      said = @visitor.message!(@desk, "Hi, is anyone there?")
      answer = @desk.message!(@visitor, "Yes!", author: @alice)

      assert_equal @thread, said.conversation
      assert_equal [said, answer], @thread.messages.oldest_first.to_a
      assert_equal [@thread], @visitor.chats.to_a
      assert_equal 1, @visitor.unread_chats_count
      assert_equal @desk, @thread.counterpart_for(@visitor)
      assert_equal @visitor, @thread.counterpart_for(@desk)
    end

    test "what the gem shows of a guest always has a fallback" do
      assert_equal "Visitor #{@visitor.id}", Chats.display_name_for(@visitor), "no name: the model's human name and id"
      assert_nil Chats.avatar_for(@visitor), "no avatar method: the views draw initials"
      assert_nil Chats.messager_url_for(@visitor)
      assert_equal "Visitor #{@visitor.id}", @thread.title_for(@desk)
      assert_equal "Visitor #{@visitor.id}", @thread.participant_for(@visitor).display_name

      named = create_visitor(email: "ana@example.com")
      assert_equal "ana@example.com", Chats.display_name_for(named)
    end

    test "a guest declares what it is not, and the gem reads it duck-typed" do
      assert_not Chats.notifications_for?(@visitor)
      assert_not Chats.blockable?(@visitor)
      assert_not Chats.streams_for?(@visitor)
      assert_not Chats.verified?(@visitor)
      assert_not Chats.grouped_inbox?(@visitor)

      assert Chats.streams_for?(@alice), "an ordinary messager has streams"
      assert Chats.streams_for?(@desk), "notifications: false alone says nothing about streams"
      assert Chats.streams_for?(nil)
      assert User.chat_streams?
      assert_not Visitor.chat_streams?

      message = @desk.message!(@visitor, "hello")
      assert_not @thread.participant_for(@visitor).notifiable_for?(message)
    end

    test "blocks are between messagers of one class: a guest is never caught in a user's" do
      block_pair!(@alice, @visitor) # same ids would collide if classes were ignored
      thread = @visitor.chat_with(@alice)

      assert_not Chats.blocked_between?(@alice, @visitor)
      assert @visitor.message!(thread, "still here").persisted?
    end

    # --- Streams -------------------------------------------------------------

    test "streams: false — a message to a guest broadcasts nothing to an inbox, a badge or a dock it lacks" do
      perform_enqueued_jobs { @visitor.message!(@thread, "first") }
      Rails.cache.clear
      events = []
      Chats.on(:unread_changed) { |messager:, conversation:| events << [messager, conversation] }

      %i[chats_inbox chats_badge chats_dock].each do |stream|
        assert_no_turbo_stream_broadcasts([@visitor, stream]) do
          perform_enqueued_jobs { @desk.message!(@thread, "answer on #{stream}") }
        end
      end

      assert_equal [[@visitor, @thread]] * 3, events, "the event is the app's: it still fires for the guest"
    end

    test "streams: false — the conversation still gets the bubble, and the other side its own streams" do
      bubble = capture_turbo_stream_broadcasts(@thread) do
        badge = capture_turbo_stream_broadcasts([@desk, :chats_badge]) do
          perform_enqueued_jobs { @visitor.message!(@thread, "from the widget") }
        end
        assert(badge.any? { |stream| stream["action"] == "replace" })
      end

      append = bubble.find { |stream| stream["action"] == "append" }
      assert_includes append.to_html, "from the widget"
      assert_includes append.to_html, %(data-sender-key="#{Chats.messager_key(@visitor)}")
    end

    test "streams: false — no job is enqueued for the guest at all" do
      perform_enqueued_jobs { @visitor.message!(@thread, "first") }
      Rails.cache.clear

      @desk.message!(@thread, "answer")

      refreshed = enqueued_jobs.select { |job| job["job_class"] == "Chats::InboxRefreshJob" }
      assert_equal 1, refreshed.size, "the desk's inbox, not the visitor's"
      assert_includes refreshed.sole["arguments"].to_s, @desk.to_global_id.to_s
    end

    # --- Read state ----------------------------------------------------------

    test "a guest's read says Seen to the conversation and nothing to streams of its own" do
      @desk.message!(@thread, "read me")
      perform_enqueued_jobs
      seat = @thread.participant_for(@visitor)

      seen = capture_turbo_stream_broadcasts(@thread) do
        assert_no_turbo_stream_broadcasts([@visitor, :chats_badge]) do
          assert_no_turbo_stream_broadcasts([@visitor, :chats_inbox]) do
            perform_enqueued_jobs { seat.read! }
          end
        end
      end

      assert(seen.any? { |stream| stream["target"] == dom_id(@thread, :read_state) })
      assert_equal 0, seat.unread_count
    end

    test "read!(broadcast: false) advances the horizon, fires the events, and broadcasts nothing" do
      thread = @alice.chat_with(@desk)
      @desk.message!(thread, "read me quietly")
      perform_enqueued_jobs
      seat = thread.participant_for(@alice)
      read = capture_chats_events(:conversation_read) do
        changed = capture_chats_events(:unread_changed) do
          assert_nothing_new_on(thread) do
            assert_nothing_new_on([@alice, :chats_badge]) do
              assert_nothing_new_on([@alice, :chats_inbox]) do
                perform_enqueued_jobs { assert_equal seat, seat.read!(broadcast: false) }
              end
            end
          end
          assert_no_enqueued_jobs
        end
        assert_equal [{ messager: @alice, conversation: thread }], changed
      end

      assert_equal [{ conversation: thread, participant: seat }], read
      assert_equal 0, seat.unread_count
      assert_not_nil seat.reload.last_read_at
    end

    test "mark_read_by! passes broadcast: along, and still broadcasts by default" do
      thread = @alice.chat_with(@desk)
      @desk.message!(thread, "one")
      perform_enqueued_jobs

      assert_nothing_new_on([@alice, :chats_badge]) do
        perform_enqueued_jobs { thread.mark_read_by!(@alice, broadcast: false) }
      end

      @desk.message!(thread, "two")
      perform_enqueued_jobs
      streams = capture_turbo_stream_broadcasts([@alice, :chats_badge]) do
        perform_enqueued_jobs { thread.mark_read_by!(@alice) }
      end
      assert(streams.any? { |stream| stream["action"] == "replace" })
    end

    # --- Typing --------------------------------------------------------------

    test "typing!(by:) tells the conversation a guest is typing, with no engine request" do
      streams = capture_turbo_stream_broadcasts(@thread) do
        assert @thread.typing!(by: @visitor)
      end

      typing = streams.find { |stream| stream["action"] == "chats_typing" }
      assert_equal dom_id(@thread, :typing), typing["target"]
      assert_equal "Visitor #{@visitor.id}", typing["data-name"]
      assert_equal Chats.messager_key(@visitor), typing["data-key"]
    end

    test "typing! is throttled per typist and conversation, and lets the bundled composer's pace through" do
      assert @thread.typing!(by: @visitor)

      assert_nothing_new_on(@thread) do
        assert_not @thread.typing!(by: @visitor), "a second ping right away is not a second broadcast"
      end
      assert @thread.typing!(by: @desk), "another typist has a throttle of their own"
      assert @visitor.chat_with(@alice).typing!(by: @visitor), "and so has another conversation"

      # The bundled composer's interval, to the microsecond (`travel` rounds
      # the clock down to the second).
      travel_to(2.5.seconds.from_now, with_usec: true) do
        assert @thread.typing!(by: @visitor)
      end
    end

    test "typing! says no without broadcasting: the flag off, a stranger, someone who left" do
      group = @alice.chat_with(@desk, create_user(name: "Bob"), title: "Trip")
      group.participant_for(@desk).leave!

      assert_no_turbo_stream_broadcasts(@thread) do
        assert_not @thread.typing!(by: @alice), "not a participant"
        assert_not group.typing!(by: @desk), "left"
        assert_not @thread.typing!(by: nil)

        Chats.config.typing_indicators = false
        assert_not @thread.typing!(by: @visitor)
      end
    end

    test "typing! still broadcasts when the cache can't hold the throttle" do
      Rails.cache.stub(:write, ->(*, **) { raise "cache down" }) do
        streams = capture_turbo_stream_broadcasts(@thread) do
          assert @thread.typing!(by: @visitor)
          assert @thread.typing!(by: @visitor)
        end

        assert_equal(2, streams.count { |stream| stream["action"] == "chats_typing" })
      end
    end

    # --- The guest who signs up ----------------------------------------------

    test "reseat! alone moves the seat: the read horizon and the thread, not who said what" do
      said = @visitor.message!(@thread, "before signing up")
      @desk.message!(@thread, "welcome")
      @thread.participant_for(@visitor).read!
      horizon = @thread.participant_for(@visitor).last_read_at

      @thread.participant_for(@visitor).reseat!(@alice)

      assert_equal @thread, @alice.chat_with(@desk), "the user's thread with the desk IS this one"
      assert_equal horizon, @thread.participant_for(@alice).last_read_at
      assert_equal 0, @alice.unread_chats_count
      assert_equal @visitor, said.reload.sender, "what was said was said by whoever said it"
      assert_empty @visitor.chats.to_a
    end

    test "reseat!(messages: true) hands over what the guest said and reacted to here, and only here" do
      said = @visitor.message!(@thread, "before signing up")
      answer = @desk.message!(@thread, "welcome", author: @alice)
      reaction = Chats::Reaction.toggle!(message: answer, reactor: @visitor, emoji: "👍")
      elsewhere = @visitor.message!(create_user(name: "Bob"), "another thread")
      stamped = said.updated_at
      travel 1.minute

      assert_no_enqueued_jobs { @thread.participant_for(@visitor).reseat!(@alice, messages: true) }

      assert_equal @alice, said.reload.sender
      assert said.sent_by?(@alice)
      assert_operator said.updated_at, :>, stamped, "an open thread's catch-up re-renders the bubble on its new side"
      assert_equal @alice, reaction.reload.reactor
      assert_equal @desk, answer.reload.sender, "the other side's messages are untouched"
      assert_equal @alice, answer.author
      assert_equal @visitor, elsewhere.reload.sender, "another conversation is another seat"
      assert_equal said, @alice.message!(@thread, "and after").conversation.messages.oldest_first.first
    end

    test "every seat of a guest is handed over one by one, and a collision is refused before anything moves" do
      taken = @alice.chat_with(@desk) # alice already has her own thread with the desk
      other = @visitor.chat_with(create_user(name: "Bob"))
      said = @visitor.message!(@thread, "mine")

      assert_raises(Chats::NotAllowedError) { @thread.participant_for(@visitor).reseat!(@alice, messages: true) }
      assert_equal @visitor, said.reload.sender
      assert_not_equal taken, @thread

      other.participant_for(@visitor).reseat!(@alice, messages: true)
      assert_includes @alice.chats, other
    end

    # --- Deleting a guest ----------------------------------------------------

    test "destroying a guest takes its seats and leaves what it said, senderless" do
      said = @visitor.message!(@thread, "remember me")
      Chats::Reaction.toggle!(message: @desk.message!(@thread, "ok"), reactor: @visitor, emoji: "👍")

      @visitor.destroy!

      assert_nil @thread.reload.participant_for(@visitor)
      assert_equal [@desk], @thread.participants.map(&:messager)
      assert_equal "remember me", said.reload.body
      assert_nil said.sender
      assert_equal I18n.t("chats.conversation.empty_title"), @thread.title_for(@desk)
      assert_equal [@thread], @desk.chats.to_a, "the desk keeps the thread"

      error = assert_raises(ActiveRecord::RecordInvalid) { @desk.message!(@thread, "anyone?") }
      assert error.record.errors.of_kind?(:base, :not_allowed), "nobody is left on the other side"
    end

    test "a guest handed over with its messages can be destroyed without a trace on the thread" do
      said = @visitor.message!(@thread, "before signing up")
      @visitor.chat_participations.each { |seat| seat.reseat!(@alice, messages: true) }

      @visitor.reload.destroy!

      assert_equal @alice, said.reload.sender
      assert_equal [@thread], @alice.chats.to_a
      assert @desk.message!(@alice, "welcome aboard").persisted?
    end

    private

    # Nothing broadcast on +stream+ WHILE the block runs
    # (assert_no_turbo_stream_broadcasts counts the whole test's).
    def assert_nothing_new_on(stream, &)
      assert_empty capture_turbo_stream_broadcasts(stream, &), "expected nothing new on #{stream.inspect}"
    end
  end
end
