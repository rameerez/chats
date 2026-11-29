# frozen_string_literal: true

module Chats
  # A messager's seat in a conversation. The +messager+ is polymorphic — any
  # `acts_as_messager` model can sit here (a User, an Organization, a support
  # Agent) — and ALL per-member state lives on this row:
  #
  #   role        "member" | "owner" (group creator/admin)
  #   last_read_at    the read horizon (see "Read state" below)
  #   muted_at        notifications muted (the gem still delivers messages;
  #                   hosts consult `notifiable?` in their notifier hook)
  #   left_at         soft-left groups (history kept, no new messages seen)
  #   last_notified_at  bookkeeping for "notify once per unread burst"
  #                     debounced notifications (see #should_notify?)
  #
  # == Read state: a horizon, not per-message receipts
  #
  # We deliberately store ONE timestamp per participant instead of a
  # per-message receipts table. A message is unread for you iff
  # `created_at > your last_read_at`; you "read" a conversation by advancing
  # the horizon. This gives unread counts, unread badges and "Seen"
  # indicators with zero extra writes per message (a receipts table writes
  # N rows per message per N participants — the classic chat-schema scaling
  # trap), and it's exactly how Basecamp's Campfire models it. If a future
  # use case truly needs per-message receipts (e.g. per-member "read by 7/9"
  # in large groups), they can be added as a new table without breaking this
  # API.
  class Participant < ApplicationRecord
    self.table_name = "chats_participants"

    ROLES = %w[member owner].freeze

    belongs_to :conversation, class_name: "Chats::Conversation", inverse_of: :participants
    belongs_to :messager, polymorphic: true

    scope :active, -> { where(left_at: nil) }
    scope :muted, -> { where.not(muted_at: nil) }

    validates :role, inclusion: { in: ROLES }
    # One-seat-per-messager uniqueness is enforced by the DB unique index
    # ONLY: Conversation#add_participant! relies on `create_or_find_by!`,
    # which needs the index violation (not a pre-insert validation) to make
    # concurrent joins race-safe. Same rationale as Conversation#direct_key.
    validate :group_must_have_room, on: :create

    # The tenant boundary at every write to a seat (joining, reseating,
    # reading, muting, leaving): only as its conversation's tenant. Not on
    # destroy: seats are only ever destroyed with their conversation (which
    # is guarded itself) or with their messager, an account that may hold
    # seats in several tenants.
    before_save { Chats::Tenancy.guard!(conversation) }

    after_update_commit :notify_departure, if: -> { saved_change_to_left_at? && left? }

    def owner? = role == "owner"
    def left? = left_at.present?
    def active? = left_at.nil?
    def muted? = muted_at.present?

    def display_name
      Chats.display_name_for(messager)
    end

    # --- Read state -----------------------------------------------------------

    # Messages this participant hasn't seen: anything newer than their read
    # horizon, excluding their own messages and deleted tombstones. The
    # explicit IS NULL leg keeps senderless SYSTEM messages counted — SQL's
    # three-valued logic would otherwise drop them (NOT(NULL = …) is NULL,
    # not TRUE). Same fix as Conversation.unread_by.
    def unread_messages
      conversation.messages.visible
                  .where("chats_messages.created_at > ?", last_read_at || Conversation::EPOCH)
                  .where(
                    "chats_messages.sender_type IS NULL OR " \
                    "NOT (chats_messages.sender_type = ? AND chats_messages.sender_id = ?)",
                    messager_type, messager_id.to_s
                  )
    end

    def unread_count
      unread_messages.count
    end

    def unread?
      unread_messages.exists?
    end

    # Advance the read horizon to now and tell everyone who cares:
    #   - the conversation stream gets a fresh read-state payload (powers the
    #     "Seen" indicator on the other side, when read receipts are on)
    #   - this messager's OWN inbox + badge refresh (their other devices/tabs
    #     should drop the unread highlight too)
    #   - the HOST gets a `:conversation_read` notifier event — but only when
    #     the horizon actually swallowed unread content. Hosts use it to keep
    #     external notification surfaces truthful (e.g. mark this chat's rows
    #     read in a notification center the moment the thread is read, so a
    #     bell badge doesn't keep advertising messages the user has already
    #     seen). Same notify hook as :message_created; error-isolated.
    #   - `:unread_changed`, in the same case, once the read has COMMITTED
    #     (inside a host's transaction that rolls back, never): it promises
    #     subscribers the count they read is the one that stands.
    #
    # `broadcast: false` advances the horizon and says nothing on any
    # stream: no "Seen" for the other side, no inbox refresh, no badge. For
    # a read nobody is watching live (an import, a backfill, a headless
    # reader whose screens are not chats'). The events still fire: they are
    # your app's, not a stream's. A messager declared `acts_as_messager
    # streams: false` (a guest in a widget) needs no flag: its read still
    # tells the conversation ("Seen"), and the gem never broadcasts to an
    # inbox, a badge or a dock it does not have.
    def read!(at: Time.current, broadcast: true)
      return self if last_read_at && last_read_at >= at

      had_unread = unread?
      connection = Chats::AfterCommit.connection_for(self.class) # the one this read writes on
      # The transaction owns the announcement (Chats::AfterCommit), the one the
      # write is in: it runs at the real commit, never for a rollback, once per
      # seat per transaction, whatever else happens to the seat meanwhile.
      self.class.transaction do
        update!(last_read_at: at)
        if had_unread
          seat = { messager: messager, conversation: conversation } # whatever becomes of the row
          Chats::AfterCommit.run(connection, key: [:unread_consumed, id]) { Chats.notify(:unread_changed, **seat) }
        end
      end
      broadcast_read if broadcast
      Chats.notify(:conversation_read, conversation: conversation, participant: self) if had_unread
      self
    end

    def mute! = update!(muted_at: Time.current)
    def unmute! = update!(muted_at: nil)

    def leave!
      return self if left?

      update!(left_at: Time.current)
      self
    end

    def notify_departure
      Chats.notify(:participant_left, participant: self)
    end
    private :notify_departure

    # Hand this seat to a different messager, keeping the read horizon, the
    # role and the history: the guest who signs up, the agent who takes over
    # a shared mailbox. The MESSAGES keep their original sender — what was
    # said was said by whoever said it.
    #
    # Direct conversations have their +direct_key+ recomputed, so the thread
    # keeps resolving through `chat_with` for the NEW pair instead of
    # stranding a duplicate.
    #
    # `messages: true` hands over what the old messager said and reacted to
    # HERE as well: the guest who signs up IS the person who wrote those
    # lines, so they become the user's (on their side of the thread, theirs
    # to edit, and still there when the guest row is deleted). An author's
    # signature is left alone: it names who wrote for the seat, not the seat.
    #
    #   visitor.chat_participations.each { |seat| seat.reseat!(user, messages: true) }
    def reseat!(new_messager, messages: false)
      raise ArgumentError, "reseat! requires a messager" if new_messager.nil?
      unless Chats.messager_class?(new_messager.class)
        raise Chats::NotAllowedError, "#{new_messager.class.name} is not a messager (acts_as_messager)"
      end

      Chats::Tenancy.refuse_foreign!(new_messager, key: Chats::Tenancy.key_of(conversation))
      refuse_reseat_conflicts!(new_messager)

      transaction do
        previous = { type: messager_type, id: messager_id }
        update!(messager: new_messager)
        hand_over_messages!(previous, new_messager) if messages
        conversation.reindex_direct_key!
      end

      self
    rescue ActiveRecord::RecordNotUnique
      # The race backstop for the checks above (two reseats, or a DM opened,
      # between the check and the write). Translated so a host never has a
      # driver-level exception poison its transaction.
      raise Chats::NotAllowedError, "that conversation already exists for the new pair"
    end

    # --- Notification etiquette (for host notifier hooks) ----------------------

    # Should the host notify this participant about +message+? Encapsulates
    # the etiquette every messaging product implements so each host doesn't
    # re-derive it: don't notify yourself, the muted, the departed — and for
    # debounced email digests, don't notify twice for the same unread burst.
    def notifiable_for?(message)
      # Headless messagers (`acts_as_messager notifications: false`) — a
      # support desk, a bot, an org mailbox — are never notifiable. This is
      # THE reason hosts no longer branch on class in their notifiers.
      return false unless Chats.notifications_for?(messager)
      return false if left? || muted?
      return false if message.sender == messager

      true
    end

    # For "email me only once until I come back" digests: true when there's
    # something unread AND we haven't already notified since the last read.
    # Pair with `mark_notified!` after actually sending.
    def should_notify?
      return false unless unread?

      last_notified_at.nil? || last_notified_at < (last_read_at || Conversation::EPOCH)
    end

    def mark_notified!(at: Time.current)
      update!(last_notified_at: at)
    end

    private

    # Everything that would make the reseat collide, checked BEFORE the
    # write. A unique-index violation inside the transaction would abort the
    # host's transaction too on PostgreSQL, so the pre-check is the real
    # guard and the RecordNotUnique rescue is only the race backstop.
    def refuse_reseat_conflicts!(new_messager)
      if conversation.participants.where.not(id: id).exists?(
        messager_type: new_messager.class.polymorphic_name, messager_id: new_messager.id
      )
        raise Chats::NotAllowedError, "that messager already has a seat in this conversation"
      end

      return unless conversation.direct?

      other = conversation.other_participants(messager).includes(:messager).first&.messager
      return if other.nil?

      key = Chats::Conversation.direct_key_for([new_messager, other], subject: conversation.subject,
                                                                      tenant: conversation.own_tenant)
      existing = Chats::Conversation.find_by(direct_key: key)
      return if existing.nil? || existing == conversation

      raise Chats::NotAllowedError,
            "#{Chats.display_name_for(new_messager)} already has a direct conversation with " \
            "#{Chats.display_name_for(other)}"
    end

    def group_must_have_room
      return if conversation.nil? || conversation.direct?

      max = Chats.config.max_group_size
      return unless max && conversation.participants.active.count >= max

      errors.add(:base, :group_full, count: max)
    end

    # What a read tells the streams: the conversation ("Seen", when read
    # receipts are on) and the reader's own inbox and badges.
    def broadcast_read
      Chats::Tenancy.broadcasting(conversation) do
        Chats::Broadcasts.read_state(conversation) if Chats.config.read_receipts
        next unless Chats.streams_for?(messager)

        Chats::Broadcasts.refresh_inbox_of(messager)
        Chats::Broadcasts.update_badge_of(messager)
      end
    end

    # The old messager's messages and reactions in THIS conversation become
    # the new one's. `update_all`: nothing is said again, so nothing is
    # broadcast or notified; `updated_at` moves so an open thread's catch-up
    # re-renders the bubbles on their new side.
    def hand_over_messages!(previous, new_messager)
      now = Time.current
      to = { type: new_messager.class.polymorphic_name, id: new_messager.id }

      conversation.messages.where(sender_type: previous[:type], sender_id: previous[:id])
                  .update_all(sender_type: to[:type], sender_id: to[:id], updated_at: now)
      Chats::Reaction.where(message_id: conversation.messages.select(:id),
                            reactor_type: previous[:type], reactor_id: previous[:id])
                     .update_all(reactor_type: to[:type], reactor_id: to[:id], updated_at: now)
    end
  end
end
