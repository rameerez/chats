# frozen_string_literal: true

# A GUEST messager: the visitor of a chat widget. Not `config.messager_class`
# (that is User), never signed in to the engine, no name and no avatar
# unless they leave an email — the least a messager can be. `streams:
# false`: they have no inbox, badge or dock for chats to broadcast to.
#
# Optionally one organization's (`chat_tenant`): the tenancy tests use that
# to prove a tenant-bound messager is refused a seat anywhere else.
class Visitor < ApplicationRecord
  acts_as_messager notifications: false, blockable: false, streams: false

  belongs_to :organization, optional: true

  def chat_tenant
    organization
  end
end
