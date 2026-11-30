# frozen_string_literal: true

module Chats
  # View helpers, available BOTH inside the engine's own views and in the
  # HOST app's views (mixed into ActionView via the engine's on_load hook,
  # the same pattern the moderate gem uses for `report_link`).
  module EngineHelper
    # Every slot the bundled views render, and the whole list of them. A
    # host drops `app/views/chats/slots/_<name>.html.erb` in and it appears;
    # a name that isn't here renders nothing.
    #
    # `message_menu` renders inside a <template>: a message's menu
    # (long-press, right-click, the desktop "⋯"), which chats--thread
    # CLONES into the popup. Items are `chats-popup__item` links or
    # `button_to` forms (both survive the clone, which gives a form the
    # page's own CSRF token), and the partial gets `message:` only: the
    # bubble is one render per broadcast for every viewer.
    # `data-chats-other-only` keeps an item off the viewer's own messages
    # (a Report), `data-chats-own-only` off the others'. A link leaving the
    # thread wants `data-turbo-frame="_top"`.
    SLOTS = %w[
      inbox_top
      inbox_empty
      conversation_header_actions
      composer_actions
      locked_composer
      message_meta
      message_menu
      dock_panel_footer
    ].freeze

    # The "message this person" affordance for host pages — a listing, a
    # profile, an order. Renders nothing when there's no viewer, the viewer
    # IS the target, or policy/blocks forbid the pair, so it's always safe
    # to drop into a page unconditionally:
    #
    #   <%= chat_button_to @driver, about: @ride, label: "Chat with driver" %>
    #
    # `dock: true` opens the conversation in a floating window of the
    # messaging dock (`chats_dock`) instead of navigating to it. It belongs
    # with `chats_dock` on the same page: without the dock the button's Turbo
    # Stream has nowhere to land and nothing happens.
    #
    # The recipient/subject travel as SIGNED GlobalIDs (purpose-scoped,
    # minted here, verified in Chats::ConversationsController#create), so the
    # endpoint never trusts raw polymorphic params. `expires_in: nil` because
    # these buttons sit on long-lived pages — the default 1-month sgid expiry
    # would quietly break stale tabs.
    def chat_button_to(other, about: nil, label: nil, dock: false, **html_options)
      viewer = chats_viewer
      return if viewer.nil? || other.nil? || viewer == other
      return unless Chats.can_message?(viewer, other)

      params = { recipient_sgid: other.to_sgid(expires_in: nil, for: :chats_recipient).to_s }
      params[:subject_sgid] = about.to_sgid(expires_in: nil, for: :chats_subject).to_s if about
      params[:dock] = 1 if dock

      button_to(
        label || I18n.t("chats.buttons.chat"),
        chats_routes.conversations_path,
        params: params,
        method: :post,
        **html_options
      )
    end

    # A live unread-conversations badge, embeddable on ANY page (nav bars,
    # tab docks). Subscribes to the messager's badge stream so it updates in
    # real time without refreshing the page it sits on (see
    # Chats::Broadcasts for why badges get their own stream).
    #
    # The viewer's own badge also catches up on updates its stream missed
    # (the chats--unread-badge controller asks GET /badge on a reconnect, on
    # a return to a hidden page, on a restored page). Its wrapper is
    # `display: contents` in chats.css, so it changes no layout.
    def chats_unread_badge(messager = chats_viewer)
      return if messager.nil?

      badge = safe_join([
                          turbo_stream_from(*Chats.stream_for(messager, :chats_badge)),
                          render(partial: "chats/shared/unread_badge", locals: { count: messager.unread_chats_count })
                        ])
      return badge unless messager == chats_viewer

      tag.span(badge, class: "chats-unread-badge-live",
                      data: { controller: "chats--unread-badge",
                              "chats--unread-badge-url-value": chats_routes.badge_conversations_path })
    end

    # The messaging dock, LinkedIn / Steam style: a bar in the bottom-right
    # corner with the unread badge, a panel of recent conversations, and
    # floating conversation windows. One line in the host's layout:
    #
    #   <%= chats_dock %>
    #
    # Renders nothing for a signed-out visitor, and nothing on the engine's
    # own pages (the inbox, a thread): those already ARE the messaging UI,
    # and a window there would duplicate the thread's DOM ids the live
    # streams address. The dock is permanent across Turbo visits, so the
    # server can't take it away on the next page: it also hides ITSELF on
    # any page carrying `data-chats-dock-hide` (the engine's pages do; put
    # it on your own messaging pages). `everywhere: true` renders it on the
    # engine's pages and ignores data-chats-dock-hide (it still never opens
    # a window for a conversation the page itself shows).
    #
    #   windows:   how many windows may be open at once (3, and never more
    #              than fit beside the panel: 2 at 1280px, 1 at 768px)
    #   recent:    how many conversations the panel lists (10)
    #   launcher:  false drops the phone's floating buttons (the dock's and
    #              the tray's), for a host that opens the sheet from its own
    #              nav (see chats_dock_toggle)
    #
    # The block is the TRAY: items other surfaces put in the corner, beside
    # the bar (`chats_tray_item`; support_desk's `support_launcher` is one):
    #
    #   <%= chats_dock do %>
    #     <%= support_launcher %>
    #   <% end %>
    #
    # With nobody signed in there is no dock, but the block's items still
    # render, in a corner of their own (chats_tray). On the engine's own
    # pages nothing does, tray included: those pages hide the dock anyway.
    def chats_dock(windows: 3, recent: 10, launcher: true, everywhere: false, &tray)
      return if chats_engine_page? && !everywhere

      viewer = chats_viewer
      items = chats_tray_items(&tray)
      return chats_tray_corner(items, launcher: launcher) if viewer.nil?

      render(partial: "chats/dock/dock",
             locals: { viewer: viewer, windows: windows, recent: recent, launcher: launcher, everywhere: everywhere,
                       tray: items })
    end

    # The tray on its own, for a host with no messaging dock (or a page with
    # nobody signed in): the dock's corner, same look and same variables,
    # holding only +block+'s items.
    #
    #   <%= chats_tray do %>
    #     <%= chats_tray_item :help, label: "Help", icon: help_icon do %>…<% end %>
    #   <% end %>
    #
    # Inside a `chats_dock` block it renders the items alone, so a launcher
    # helper can always wrap itself in chats_tray and work in both places.
    # Renders nothing when the block renders nothing.
    def chats_tray(launcher: true, &block)
      return capture(&block) if @chats_tray_open

      items = chats_tray_items(&block)
      chats_tray_corner(items, launcher: launcher) if items
    end

    # One item of the tray: closed, a tab on the bottom edge beside the bar
    # (a round button on a phone); open, a panel with the dock's skin (the
    # full-screen sheet on a phone). The block is the panel's content.
    #
    #   key:        its stable name ("help"): its id, its memory
    #   label:      the closed tab's words ("Need help?")
    #   title:      the open panel's title (HTML allowed; the label by default)
    #   icon:       HTML for the tab and the round button
    #   badge:      HTML: a `chats_tray_badge` and the stream that replaces it
    #   badge_url:  a GET answering that replace, asked when the stream may
    #               have missed one
    #
    # The content may carry `data-chats-tray-refresh` (its frame reloads when
    # the badge's count moves) and a frame `data-chats-tray-home="url"` (where
    # it goes back to rather than show a conversation the page already does).
    def chats_tray_item(key, label:, icon: nil, title: label, badge: nil, badge_url: nil, &block)
      render(partial: "chats/tray/item",
             locals: { key: key, label: label, title: title, icon: icon, badge: badge, badge_url: badge_url,
                       body: block ? capture(&block) : nil })
    end

    # An item's badge, hidden at zero: what its owner's stream replaces (by
    # +id+) when the count moves.
    def chats_tray_badge(count, id:)
      render(partial: "chats/tray/badge", locals: { count: count.to_i, id: id })
    end

    # The data that makes ANY link to a conversation — a recent-list row, a
    # host's own link — open that conversation's dock window instead of
    # navigating, when a dock is on the page. The link stays a real link: a
    # modified click, a page without the dock, or no JavaScript navigates.
    #
    #   <%= link_to "Chat", chats.conversation_path(c), data: chats_dock_opener(c) %>
    def chats_dock_opener(conversation)
      { chats_dock_conversation_id: conversation.id }
    end

    # The data that makes a host's own Messages link open the dock's panel
    # (the full-screen sheet on a phone) instead of navigating, when a dock
    # is on the page. Pair it with `chats_dock(launcher: false)` to replace
    # the phone's floating button with your nav's. Without the dock, or
    # without JavaScript, the link goes where its href says.
    #
    #   <%= link_to "Messages", chats.conversations_path, data: chats_dock_toggle %>
    def chats_dock_toggle
      { chats_dock_toggle: true }
    end

    # The CLDR plural categories JavaScript's Intl.PluralRules answers with.
    PLURAL_CATEGORIES = %i[zero one two few many other].freeze

    # Every plural form of +key+ the current locale provides, for client-side
    # pluralization ({ one: "…", few: "…", other: "…" }). The gem ships
    # one/other; a host adds the forms its languages need (Polish few/many,
    # Arabic zero/two…) in its own locale files. Empty when the key is
    # missing, never a "translation missing" string.
    def chats_plural_forms(key)
      forms = I18n.t(key, default: {})
      forms.is_a?(Hash) ? forms.slice(*PLURAL_CATEGORIES) : {}
    end

    # Whether +viewer+ muted +conversation+, read from the preloaded seats
    # (the inbox loads them), so a row costs no query for it.
    def chats_muted?(conversation, viewer)
      return false if viewer.nil?

      conversation.participants.any? do |seat|
        seat.muted? && seat.messager_type == viewer.class.polymorphic_name && seat.messager_id == viewer.id
      end
    end

    # An avatar for any messager: whatever `config.messager_avatar` returns
    # (URL / ActiveStorage attachment / variant) or an initials placeholder.
    def chats_messager_avatar(messager, css_class: "chats-avatar", loading: "eager")
      name = Chats.display_name_for(messager).presence || "?"
      source = begin
        avatar = Chats.avatar_for(messager)
        # An ActiveStorage attachment that isn't attached renders as a broken
        # image — treat it as "no avatar" instead.
        avatar.respond_to?(:attached?) && !avatar.attached? ? nil : avatar
      end

      if source
        image_tag chats_avatar_image_source(source), alt: name, class: css_class, loading: loading
      else
        initials = name.split.first(2).map { |word| word[0] }.join.upcase
        tag.span(initials, class: "#{css_class} chats-avatar--initials", "aria-hidden": true)
      end
    end

    # WhatsApp-style compact timestamps, deliberately numeric so they need no
    # date-name translations (many apps don't bundle rails-i18n; the gem must
    # not require it): today → "14:05", this week-ish → "9/6", older → "9/6/25".
    def chats_timestamp(time)
      return "" if time.nil?

      local = time.in_time_zone
      if local.today?
        local.strftime("%H:%M")
      elsif local.year == Time.current.year
        local.strftime("%-d/%-m")
      else
        local.strftime("%-d/%-m/%y")
      end
    end

    # The inbox-row preview line for a conversation's latest message.
    def chats_preview_for(conversation, viewer)
      message = conversation.last_message
      return I18n.t("chats.inbox.no_messages") if message.nil?

      text =
        if message.deleted?
          I18n.t("chats.message.deleted")
        elsif message.body.present?
          message.body.truncate(90)
        elsif message.attachments?
          "📷 #{I18n.t("chats.message.attachment")}"
        else
          ""
        end

      # Tombstones read as a statement ("Message deleted") — never prefixed.
      # Otherwise: "You:" for own messages, and in GROUPS the sender's first
      # name (WhatsApp-style), since "who said it" is ambiguous there. System
      # messages (no sender) stay bare.
      prefix =
        if message.deleted?
          nil
        elsif message.sent_by?(viewer)
          I18n.t("chats.inbox.you_prefix")
        elsif conversation.group? && message.sender
          "#{Chats.display_name_for(message.sender).split.first}:"
        end
      [prefix, text].compact.join(" ")
    end

    # The avatar shown on an inbox row: the counterpart's (direct) or an
    # initials disc from the group name.
    def chats_conversation_avatar(conversation, viewer)
      if conversation.direct?
        chats_messager_avatar(conversation.counterpart_for(viewer))
      else
        initials = conversation.title_for(viewer).split.first(2).map { |word| word[0] }.join.upcase
        tag.span(initials.presence || "👥", class: "chats-avatar chats-avatar--initials chats-avatar--group",
                                           "aria-hidden": true)
      end
    end

    # --- Slots ----------------------------------------------------------------
    #
    # Named extension points the bundled views render WHEN a partial exists
    # at `chats/slots/_<name>`. Hosts (and engines mounted on top of chats,
    # like support_desk) drop a file in and it appears; nobody has to eject
    # a whole screen to add one row or one button. Absent slots cost one
    # memoized template lookup and render nothing.
    #
    #   app/views/chats/slots/_inbox_top.html.erb
    #
    # The slots: inbox_top, inbox_empty, conversation_header_actions,
    # composer_actions, locked_composer, message_meta, message_menu,
    # dock_panel_footer.
    def chats_slot(name, **locals)
      return unless chats_slot?(name)

      render(partial: "chats/slots/#{name}", locals: locals)
    end

    # Whether a slot partial exists. Memoized per view instance, so a slot
    # rendered inside a collection costs ONE lookup per request, not one per
    # row. Anything outside SLOTS is ignored rather than looked up: the slot
    # names are a contract, and a typo should render nothing instead of
    # quietly becoming a new extension point nobody documented.
    def chats_slot?(name)
      key = name.to_s
      return false unless Chats::EngineHelper::SLOTS.include?(key)

      @chats_slots ||= {}
      return @chats_slots[key] if @chats_slots.key?(key)

      @chats_slots[key] = lookup_context.exists?("chats/slots/#{key}", [], true)
    end

    # --- Messager display -----------------------------------------------------

    # Whether block/report affordances apply to this messager. False for
    # `acts_as_messager blockable: false` (a support desk, a bot) — the
    # bundled views hide the affordance instead of asking hosts to branch on
    # class.
    def chats_blockable?(messager)
      Chats.blockable?(messager)
    end

    # A messager's profile URL per `config.messager_url`, or nil.
    def chats_messager_url(messager)
      Chats.messager_url_for(messager)
    end

    # A messager's name, linked to their profile when `config.messager_url`
    # gives one and plain text when it doesn't — so the gem never renders a
    # dead anchor or assumes a `user_path` exists.
    def chats_messager_name(messager, css_class: nil)
      name = Chats.display_name_for(messager)
      url = chats_messager_url(messager)

      url.present? ? link_to(name, url, class: css_class) : tag.span(name, class: css_class)
    end

    # The "official account" mark for a messager declared `acts_as_messager
    # verified: true`, and NIL for everyone else — so any view, bundled or
    # host, can drop it next to a name unconditionally:
    #
    #   <%= chats_messager_name(author) %><%= chats_verified_badge(author) %>
    #
    # `config.verified_badge` swaps the glyph for the host's own design
    # system; the default renders `chats/shared/_verified_badge`, whose
    # colour is the `--chats-verified` CSS variable.
    def chats_verified_badge(messager)
      return unless Chats.verified?(messager)

      custom = Chats.config.verified_badge
      return custom.call(messager) if custom

      render(partial: "chats/shared/verified_badge", locals: { messager: messager })
    end

    # The signature line under a signed message ("— Lucía G."), or nil.
    def chats_message_signature(message)
      Chats.message_signature_for(message)
    end

    # --- Grouped inbox rows ---------------------------------------------------

    # Where a stacked inbox row goes: straight to the thread when the stack
    # holds exactly one conversation, otherwise to the stack itself.
    def chats_group_path(group)
      return chats_routes.conversation_path(group.conversation) if group.single?

      chats_group_path_for(group.messager)
    end

    # The stack list for a messager: the host's `group_path:` callable when
    # `acts_as_messager` declared one (support_desk points it at its own
    # screen), else chats' own filtered inbox.
    def chats_group_path_for(messager)
      custom = messager.class.try(:chat_group_path)
      path = custom&.call(chats_viewer)

      path.presence || chats_routes.conversations_path(with: Chats.inbox_with_sgid(messager))
    end

    # The messaging page's title: the inbox's, or +conversation+'s.
    # `config.page_title` when the host sets one, else the localized
    # `chats.page_title.*`. ONE source for both ways a conversation opens:
    # the bundled pages hand it to `content_for :title` on a full visit, and
    # the two-pane page's pane carries it (`data-title`) for chats--split to
    # give the tab when a row opens it, since Turbo leaves <head> alone then.
    def chats_page_title(conversation = nil)
      viewer = chats_current_messager
      custom = Chats.config.page_title&.call(conversation, viewer)
      return custom.to_s if custom.present?
      return t("chats.page_title.inbox") unless conversation

      t("chats.page_title.conversation", name: conversation.title_for(viewer))
    end

    # The gem's bundled stylesheet (CSS-variable themed — see chats.css).
    # Called from the engine's own views; hosts that eject + restyle the
    # views with their own framework simply don't include it.
    def chats_styles
      stylesheet_link_tag "chats", "data-turbo-track": "reload"
    end

    # Engine URL helpers that work from EVERY render context — this is more
    # subtle than it looks, and the reason the broadcast partials use it:
    #
    #   * host views & the broadcast renderer (Turbo broadcasts render through
    #     the host's ApplicationController renderer — no engine request, no
    #     SCRIPT_NAME): the mounted proxy (`chats.`) carries the mount prefix
    #     baked in at mount time, so URLs come out right with no request.
    #   * engine views during requests: the engine controller inherits from
    #     the host's ApplicationController, so the proxy is available there
    #     too (and bare helpers would also work — the proxy just works
    #     everywhere).
    #   * no mount at all (bare view tests): fall back to the engine's own
    #     url_helpers (prefix-less, but nothing better exists without a mount).
    #
    # NOTE: assumes the default mount name (`mount Chats::Engine => "/x"`
    # auto-names the proxy `chats`). Hosts using `as: :something_else` should
    # override this helper.
    def chats_routes
      respond_to?(:chats) ? chats : Chats::Engine.routes.url_helpers
    end

    private

    # The current messager in whatever context the helper runs (host or
    # engine view), resolved through the configured controller method.
    def chats_viewer
      method_name = Chats.config.current_messager_method
      respond_to?(method_name) ? send(method_name) : nil
    end

    # The tray block's items, or nil when it renders nothing. Captured as
    # "inside a tray", so a chats_tray in it renders its items alone.
    def chats_tray_items(&block)
      return if block.nil?

      outer = @chats_tray_open
      @chats_tray_open = true
      capture(&block).presence
    ensure
      @chats_tray_open = outer
    end

    # The tray in a corner of its own, remembered under the viewer's key (or
    # "guest"): nothing without items.
    def chats_tray_corner(items, launcher:)
      return if items.nil?

      viewer = chats_viewer
      render(partial: "chats/tray/corner",
             locals: { tray: items, owner: viewer ? Chats.messager_key(viewer) : "guest", launcher: launcher })
    end

    # Whether this view is one of the engine's own screens.
    def chats_engine_page?
      respond_to?(:controller) && controller.is_a?(Chats::ApplicationController)
    end

    # Active Storage routes are drawn on the host app, not on this isolated
    # engine. A bare `image_tag variant` is fine in normal host views, but
    # inside engine views it asks the engine route set to polymorphically
    # resolve ActiveStorage::VariantWithRecord and can fall through to
    # `to_model`. Build the same proxy/redirect routes Rails would build,
    # explicitly against the host route set, before `image_tag` sees it.
    def chats_avatar_image_source(source)
      return source unless chats_active_storage_source?(source)

      routes = chats_main_routes

      if source.respond_to?(:variation) && source.respond_to?(:blob)
        routes.rails_representation_url(source, only_path: true)
      elsif source.respond_to?(:blob)
        routes.rails_blob_url(source.blob, only_path: true)
      elsif source.respond_to?(:signed_id) && source.respond_to?(:filename)
        routes.rails_blob_url(source, only_path: true)
      else
        source
      end
    end

    def chats_active_storage_source?(source)
      defined?(ActiveStorage) && source.class.name.start_with?("ActiveStorage::")
    end

    def chats_main_routes
      respond_to?(:main_app) ? main_app : Rails.application.routes.url_helpers
    end
  end
end

# Expose the helpers to the HOST app's views (isolated engines don't share
# helpers automatically). The hook lives HERE, at the bottom of the file that
# defines the constant — not in an engine initializer — so it's
# self-resolving: whenever this file loads (eager load, autoload on first
# use, or the engine's to_prepare touch), the constant already exists by the
# time the hook can possibly run. Registering it from an initializer instead
# would blow up at boot in hosts where ActionView is already loaded during
# initializers (web-console does this) because `include Chats::EngineHelper`
# would fire before the autoloader is ready. Same pattern as the moderate
# gem's report_link helper.
if defined?(ActiveSupport)
  ActiveSupport.on_load(:action_view) do
    include Chats::EngineHelper
  end
end
