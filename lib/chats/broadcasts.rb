# frozen_string_literal: true

require "action_view/record_identifier"

module Chats
  # ALL of the gem's real-time fan-out, in one file — read this and you know
  # the entire live behavior. Four streams exist:
  #
  #   1. The CONVERSATION stream (`turbo_stream_from @conversation` on the
  #      thread page): surgical message append/replace/remove, the read-state
  #      payload, and the typing custom action. One render per event, shared
  #      by every subscriber — bubbles are rendered VIEWER-AGNOSTIC and the
  #      `chats--thread` Stimulus controller aligns own-vs-other client-side
  #      (comparing each bubble's sender key against its own `me` value),
  #      which is what makes a single broadcast render possible at all.
  #   2. The per-messager INBOX stream (`[messager, :chats_inbox]`, subscribed
  #      only on the inbox page): we broadcast Turbo 8 page REFRESHES instead
  #      of surgically patching rows. An inbox row is intensely per-viewer
  #      (unread badge, bold state, ordering), so patching it from a shared
  #      broadcast would force per-viewer renders of per-viewer partials;
  #      a refresh makes each client re-request the page and get a correct,
  #      personalized render with morphing + scroll preservation for free.
  #      At most one is queued per messager at a time (see
  #      refresh_inbox_of). https://turbo.hotwired.dev/handbook/streams
  #
  #   3. The per-messager BADGE stream (`[messager, :chats_badge]`,
  #      subscribable from ANY page via the `chats_unread_badge` helper —
  #      e.g. a bottom-nav dock): a tiny `update` of the badge element.
  #      Deliberately separate from the inbox stream — if badges rode on it,
  #      every page embedding a badge would full-refresh on every message.
  #
  #   4. The per-messager DOCK stream (`[messager, :chats_dock]`, subscribed
  #      by the messaging dock — `chats_dock`). One render per participant
  #      per event (chats/dock/_update), carrying up to two things:
  #        * the dock's BADGES, with the same count as stream 3, whenever the
  #          badge moves (a message for them, a read of theirs);
  #        * the SIGNAL (chats/dock/_signal), replaced so the dock's
  #          controller sees it connect: reload the recent list, and — for a
  #          new message the participant should hear about — which
  #          conversation it was, from whom, how much is unread there, and
  #          that its window may pop open. Senders and edits/deletes get the
  #          signal too (their lists reorder), never the pop-up.
  #      The hint names a conversation only to a participant who can SEE it
  #      (`messager.chats`: blocks and `inbox_scope` applied) — the dock's
  #      own list and window endpoints refuse anything else, and the stream
  #      must not tell them what those hide. No polling, no Action Cable
  #      channel of our own.
  #
  # Everything uses the `_later` variants (rendering happens in background
  # jobs, never inline in the request) except `message_destroyed`, where the
  # record is gone and can't be serialized for a job. Every job is enqueued
  # from an after_commit callback, so a broadcast never announces a write
  # that could still roll back, and never waits in memory: once the write
  # has committed, its broadcast is in the job queue.
  #
  # A broadcast can still be missed — Action Cable has no replay, and a
  # client whose socket is down when it is sent never gets it. The client
  # side catches up (chats/recovery.js: on reconnect, on return to a hidden
  # page, on network-online, on a back/forward-cache restore), so every
  # surface fed by these streams heals without polling.
  module Broadcasts
    extend ActionView::RecordIdentifier # dom_id

    MESSAGE_PARTIAL = "chats/messages/message"
    BADGE_PARTIAL = "chats/shared/unread_badge"
    DOCK_UPDATE_PARTIAL = "chats/dock/update"
    READ_STATE_PARTIAL = "chats/conversations/read_state"
    # The inbox stream's whole payload. Built once, with no request id.
    INBOX_REFRESH = %(<turbo-stream action="refresh" method="morph" scroll="preserve"></turbo-stream>)
    # How long a queued inbox refresh stands for the writes after it.
    INBOX_REFRESH_PENDING = 2.seconds

    class << self
      def message_created(message)
        conversation = message.conversation

        in_tenant_of(conversation) do
          Turbo::StreamsChannel.broadcast_append_later_to(
            *Chats.stream_for(conversation),
            target: dom_id(conversation, :messages),
            partial: MESSAGE_PARTIAL,
            locals: { message: message }
          )

          fan_out_inboxes(conversation, skip_badge_for: message.sender, message: message)
        end
      end

      def message_updated(message)
        in_tenant_of(message.conversation) do
          Turbo::StreamsChannel.broadcast_replace_later_to(
            *Chats.stream_for(message.conversation),
            target: dom_id(message),
            partial: MESSAGE_PARTIAL,
            locals: { message: message }
          )

          # Edits/deletes change the inbox preview when they touch the latest
          # message; a refresh is debounced and cheap, so just fan out.
          fan_out_inboxes(message.conversation, badges: false)
        end
      end

      def message_destroyed(message)
        in_tenant_of(message.conversation) do
          # Hard delete: the row is gone — broadcast synchronously (nothing to
          # serialize into a job) and let inboxes re-render.
          Turbo::StreamsChannel.broadcast_remove_to(
            *Chats.stream_for(message.conversation),
            target: dom_id(message)
          )

          fan_out_inboxes(message.conversation, badges: false)
        end
      end

      # The viewer-agnostic read-state payload (a hidden element carrying
      # every participant's read horizon as JSON). The thread controller
      # turns it into a per-viewer "Seen" indicator client-side.
      def read_state(conversation)
        in_tenant_of(conversation) do
          Turbo::StreamsChannel.broadcast_replace_later_to(
            *Chats.stream_for(conversation),
            target: dom_id(conversation, :read_state),
            partial: READ_STATE_PARTIAL,
            locals: { conversation: conversation }
          )
        end
      end

      # Ephemeral "X is typing…" — a Turbo Stream CUSTOM ACTION (registered
      # in chats/thread_controller.js as Turbo.StreamActions.chats_typing),
      # carrying the typist in attributes. Nothing is persisted; if nobody's
      # subscribed it evaporates, which is exactly right for presence-ish
      # signals. No `_later`: typing is only meaningful NOW.
      #
      # The broadcast alone. Conversation#typing! is the entry point a host
      # calls: it asks the feature flag, the typist's seat and the throttle
      # first.
      def typing(conversation, messager)
        Turbo::StreamsChannel.broadcast_action_to(
          *Chats.stream_for(conversation),
          action: :chats_typing,
          target: dom_id(conversation, :typing),
          attributes: {
            "data-name" => Chats.display_name_for(messager),
            "data-key" => Chats.messager_key(messager)
          }
        )
      end

      # Straight into the job queue, NOT `broadcast_refresh_later_to`: that
      # one first parks the refresh for half a second in an in-process
      # timer (Turbo::Debouncer, a Concurrent::ScheduledTask) and only then
      # enqueues the job, so a deploy or a crash inside that half second
      # drops the refresh with nothing left to retry it.
      #
      # One job per messager at a time. A refresh carries no data — the
      # client re-requests its inbox — so while one is queued and hasn't
      # started, it covers every write that commits before it runs: a burst
      # (five messages in a 100-person group) is one job per participant,
      # not five. A marker in Rails.cache says one is queued; the job removes
      # it as it STARTS, before it broadcasts, so a write that still finds
      # the marker has committed before that broadcast, and a write after
      # it queues the next job. Every way the marker can go wrong costs an
      # extra job, never a missed refresh: a cache without it (null store,
      # a per-process memory store, an eviction) just doesn't coalesce, and
      # the marker expires after INBOX_REFRESH_PENDING, so a job lost from
      # the queue holds nothing back for longer than that.
      # Refreshes that still arrive close together merge on the client:
      # Turbo runs one page refresh for refreshes within 150 ms of each
      # other (Session#pageRefreshDebouncePeriod), and chats--refresh-inbox
      # reruns one that landed mid-visit, which Turbo would ignore.
      #
      # The marker goes up BEFORE the enqueue, so another write can find it
      # while the enqueue is still in flight and count on that refresh. An
      # enqueue that fails is therefore tried once more, and if the queue
      # refuses again the refresh is broadcast right here: the writes that
      # counted on it are never left without one. The failure is reported to
      # Rails.error, not raised: the write has committed, and the refresh is
      # out.
      #
      # Only a marker that is really there means a refresh is queued. A store
      # that can't hold it (RedisCacheStore answers nil when the write
      # fails, any store may raise) means nothing about the queue, so this
      # write queues its own refresh.
      def refresh_inbox_of(messager)
        return if inbox_refresh_queued?(inbox_refresh_marker(messager))
        return if 2.times.any? { enqueue_inbox_refresh(messager) } # once more if the first fails

        refresh_inbox_now(messager)
      end

      # The job's half (Chats::InboxRefreshJob): take the marker down, then
      # broadcast. `method: morph, scroll: preserve` ride on the tag, so the
      # inbox morphs in place whatever the host layout's refresh meta says.
      # No request id: one refresh may answer writes from several requests,
      # and a tab that skipped it as "its own" would miss the others'.
      def refresh_inbox_now(messager)
        begin
          Rails.cache.delete(inbox_refresh_marker(messager))
        rescue StandardError => e
          Rails.error.report(e, handled: true) # the marker expires on its own; the refresh goes out regardless
        end
        Turbo::StreamsChannel.broadcast_stream_to(*Chats.stream_for(messager, :chats_inbox), content: INBOX_REFRESH)
      end

      # The unread badges of +messager+: the nav badge (stream 3) and the
      # dock's (stream 4), with the signal that tells the dock what changed.
      # +conversation+ and +message+ say what happened (both nil for a
      # read); +participant+ is the messager's seat there.
      def update_badge_of(messager, conversation: nil, message: nil, participant: nil)
        # Counted at broadcast-enqueue time: the badge is advisory UI; a
        # count that's seconds stale self-heals on the next event. The SAME
        # count the page renders (`chats_unread_badge`), so what the inbox
        # scope hides never lights the badge. Counted once for both.
        count = messager.unread_chats_count

        # REPLACE, not update: the partial renders the whole badge element
        # (its id included) — an `update` would nest it inside the existing
        # element and duplicate the id. Replace keeps it idempotent.
        Turbo::StreamsChannel.broadcast_replace_later_to(
          *Chats.stream_for(messager, :chats_badge),
          target: "chats_unread_badge",
          partial: BADGE_PARTIAL,
          locals: { count: count }
        )

        update_dock_of(messager, count: count, conversation: conversation, message: message, participant: participant)
      end

      # The dock's update (stream 4): the badges when +count+ is given, and
      # the signal. A conversation the messager cannot see is never named:
      # its badge count is still truthful, the signal is simply not sent.
      def update_dock_of(messager, count: nil, conversation: nil, message: nil, participant: nil)
        signal = dock_signal(messager, conversation, message, participant)
        return if count.nil? && signal.nil?

        Turbo::StreamsChannel.broadcast_render_later_to(
          *Chats.stream_for(messager, :chats_dock),
          partial: DOCK_UPDATE_PARTIAL,
          locals: { count: count, signal: signal }
        )
      end

      private

      # Every broadcast runs as the tenant of the conversation it announces,
      # whatever is in force where the write committed, and the jobs it
      # enqueues carry that tenant to where they render (Chats::Tenancy). A
      # plain yield without `config.tenant`.
      def in_tenant_of(conversation, &)
        Chats::Tenancy.broadcasting(conversation, &)
      end

      # Whether the queue took the job. A refusal is reported to Rails.error
      # however the adapter says it: perform_later raises, or returns false
      # (a callback aborted it), or a job that wasn't enqueued.
      def enqueue_inbox_refresh(messager)
        job = Chats::InboxRefreshJob.perform_later(messager)
        job = nil unless job.is_a?(ActiveJob::Base) # false: a callback aborted it
        return true if job&.successfully_enqueued?

        Rails.error.report(job&.enqueue_error || ActiveJob::EnqueueError.new("Chats::InboxRefreshJob was not enqueued"),
                           handled: true)
        false
      rescue StandardError => e
        Rails.error.report(e, handled: true)
        false
      end

      # Whether a refresh is already queued for this marker's messager: the
      # write was refused (false) AND the marker can be read back. Anything
      # else — this write put it up, the store answered nil or raised, the
      # marker vanished in between — is "not that we know of".
      def inbox_refresh_queued?(marker)
        written = Rails.cache.write(marker, true, unless_exist: true, expires_in: INBOX_REFRESH_PENDING)
        written == false && Rails.cache.read(marker).present?
      rescue StandardError => e
        Rails.error.report(e, handled: true)
        false
      end

      # Per tenant under tenancy, like the stream it stands for.
      def inbox_refresh_marker(messager)
        tenant = Chats.current_tenant
        marker = "chats:inbox-refresh:#{Chats.messager_key(messager)}"
        tenant ? "#{marker}:#{tenant.to_global_id.to_param}" : marker
      end

      # New activity: every active participant's inbox refreshes (including
      # the sender's — their other tabs and devices need the new ordering),
      # and every participant except the sender gets a fresh unread badge.
      # Everyone else — the sender, and every seat on an edit or a delete —
      # gets the dock's list refresh alone.
      #
      # The badge moving is also a domain moment, `:unread_changed`, for
      # every badge chats doesn't draw itself (a product gem's own count, a
      # native app's). Emitted here because this is where it happens for
      # every message, system ones included, which `:message_created`
      # deliberately skips.
      def fan_out_inboxes(conversation, skip_badge_for: nil, badges: true, message: nil)
        conversation.participants.active.includes(:messager).each do |participant|
          messager = participant.messager
          next if messager.nil?

          # A messager with no screens of its own (`acts_as_messager
          # streams: false`: a guest in a widget) is sent nothing; the
          # event is the app's and still fires.
          streams = Chats.streams_for?(messager)
          refresh_inbox_of(messager) if streams
          if badges && messager != skip_badge_for
            badge = { conversation: conversation, message: message, participant: participant }
            update_badge_of(messager, **badge) if streams
            Chats.notify(:unread_changed, messager: messager, conversation: conversation)
          elsif streams

            update_dock_of(messager, conversation: conversation)
          end
        end
      end

      # What the dock is told, or nil for nothing at all. A read (no
      # conversation) only reloads the list. A conversation the messager
      # can't see (blocked, scoped out) is never named. A new message the
      # participant would be notified about (Participant#notifiable_for?:
      # not theirs, not muted, not a headless seat) may pop its window and
      # be announced, with who it is from and how much is unread there.
      def dock_signal(messager, conversation, message, participant)
        return {} if conversation.nil?
        return nil unless messager.chats.exists?(conversation.id)

        signal = { conversation_id: conversation.id }
        return signal unless message && participant&.notifiable_for?(message)

        signal.merge(
          notify: true,
          sender_name: message.sender ? Chats.display_name_for(message.sender) : conversation.title_for(messager),
          unread_count: participant.unread_count
        )
      end
    end
  end
end
