# frozen_string_literal: true

# Pinned under "controllers/chats/..." ON PURPOSE: the stock Rails Stimulus
# setup (app/javascript/controllers/index.js) runs
# `eagerLoadControllersFrom("controllers", application)`, which scans the
# rendered importmap for ^controllers/.*_controller$ keys and registers each
# one, deriving identifiers from paths — these become "chats--thread",
# "chats--composer", etc. with ZERO host JavaScript changes. (stimulus-rails,
# app/assets/javascripts/stimulus-loading.js, registerControllerFromPath.)
#
# Hosts can override any controller by pinning the same key themselves —
# the engine's importmap is drawn FIRST (unshifted in Chats::Engine), and
# importmap-rails resolves duplicate pins last-wins.
#
# Let the host's loader decide when to fetch these modules. The stock
# eager loader imports all controllers. A lazy loader imports each one
# when its data-controller appears. Both need the same import map keys.
pin "controllers/chats/thread_controller", to: "chats/thread_controller.js", preload: false
pin "controllers/chats/composer_controller", to: "chats/composer_controller.js", preload: false
pin "controllers/chats/debounced_submit_controller", to: "chats/debounced_submit_controller.js", preload: false
pin "controllers/chats/refresh_inbox_controller", to: "chats/refresh_inbox_controller.js", preload: false
pin "controllers/chats/dock_controller", to: "chats/dock_controller.js", preload: false
pin "controllers/chats/unread_badge_controller", to: "chats/unread_badge_controller.js", preload: false
pin "controllers/chats/split_controller", to: "chats/split_controller.js", preload: false
pin "controllers/chats/tray_controller", to: "chats/tray_controller.js", preload: false

# Not a controller: what the inbox, thread, badge and dock controllers share
# to catch up on broadcasts they missed. Outside controllers/ so the eager
# loader never tries to register it.
pin "chats/recovery", to: "chats/recovery.js", preload: false
# What the dock's sheet and the tray's share: the page's inert and its scroll
# lock, held by owner.
pin "chats/sheet", to: "chats/sheet.js", preload: false
