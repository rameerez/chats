# frozen_string_literal: true

# The dummy host's TENANT: what `config.tenant` resolves to in the tenancy
# tests. A plain record; chats asks nothing of it but a GlobalID.
class Organization < ApplicationRecord
end
