# Upgrading: guests, and turning multi-tenancy on in an app that already has conversations

What the release after 0.7.2 asks of an existing install, in the order you would do it. The reference is the
README ([Guests](../README.md#-guests-messagers-without-an-account),
[Multi-tenancy](../README.md#-multi-tenancy)); this is the walk-through.

## If you only bump the gem

Nothing to migrate, nothing to configure. `chats:upgrade` writes no new migration. Two behaviours change on
their own, neither visible with the bundled views:

- The engine's typing endpoint goes through `Conversation#typing!`, which lets one broadcast through per typist
  and conversation every 2 seconds. The bundled composer pings every 2.5, so it never notices; a client of your
  own that pings faster now produces one broadcast per window, not one per ping.
- A message created with a `created_at` of its own (`message!(…, at:)`, or `messages.create!(created_at: …)` in
  an importer) becomes the conversation's last message only if it is the newest. Before, the last one *inserted*
  won, and an importer had to call `recompute_last_message!` itself. That call is now redundant, and harmless.

What you can delete:

- `conversation.messages.create!(sender: …, metadata: …)` written only because `message!` took no metadata:
  `sender.message!(conversation, body, metadata: …, at: …)` is the same message, through the public API.
- A read horizon kept outside the gem because `Participant#read!` broadcast to an inbox your reader doesn't
  have: declare the reader `acts_as_messager streams: false` (a guest), or pass `read!(broadcast: false)`.
- A typing endpoint that called `Chats::Broadcasts.typing` directly: `conversation.typing!(by: messager)` checks
  the feature flag and the typist's seat, and throttles.

## Turning multi-tenancy on

Tenancy is opt-in. Steps 1 to 3 are safe to deploy on their own. Step 4 is too when the old release has stopped
before the new one serves; on a **rolling deploy** it is not, and [the section after it](#on-a-rolling-deploy)
gives the order that is.

### 1. Add the columns

```bash
rails generate chats:tenancy
rails db:migrate
```

A nullable polymorphic `tenant` on `chats_conversations` and `chats_messages`, with an index on each. Nothing
reads them yet: until `config.tenant` is set the gem behaves exactly as before, on a schema with the columns or
without. `tenant_id` takes your app's configured key type; if your tenant model's key is of another type, edit
`type:` in the migration first. On a large `chats_messages`, build its index concurrently (the migration says
how).

### 2. Decide who belongs to a tenant

- Your tenant: any record (`Organization`, `Account`, `Workspace`).
- Messagers and subjects that are one tenant's answer `chat_tenant` (a widget visitor, a per-organization desk,
  a ticket). Ones that are global (a `User` who can be a customer of several organizations) don't, and their
  conversations are kept apart per tenant.

### 3. Move the rows you already have

Every existing conversation has no tenant. That is a partition of its own: once tenancy is on, those rows are
visible only where the resolver answers nil. Move each to its tenant *before* turning the resolver on for your
users. The method needs the columns, not the resolver; it reads across tenants, so run it inside
`Chats.without_tenant`, which is a plain `yield` while tenancy is off:

```ruby
# lib/tasks/chats_tenancy.rake, a one-off job, or a data migration
Chats.without_tenant do
  Chats::Conversation.where(tenant_id: nil).find_each do |conversation|
    organization = organization_of(conversation)   # yours: from its subject, its desk, its participants
    next if organization.nil?                      # leave it untenanted, decide later

    conversation.move_to_tenant!(organization)
  rescue Chats::NotAllowedError => e               # TenantError included
    Rails.logger.warn("chats tenancy: conversation #{conversation.id} not moved: #{e.message}")
  end
end
```

`move_to_tenant!` is one transaction per conversation: its two columns, every message's, and, for a direct
thread, its identity (`direct_key` carries the tenant, which is what gives the same pair a thread per tenant).
It refuses, moving nothing, when a participant or the subject belongs to another tenant (`Chats::TenantError`) or when the pair
already has a direct thread in the target tenant (`Chats::NotAllowedError`): merge or keep those by hand. It is
idempotent, and `move_to_tenant!(nil)` is its inverse.

How to find `organization_of` depends on your data: a conversation *about* a record (`conversation.subject`)
usually knows; a product gem's row that points at the conversation (a support ticket, through its desk) does;
failing those, a tenant-bound participant (`participant.messager.chat_tenant`).

### 4. Turn the resolver on

```ruby
# config/initializers/chats.rb
config.tenant = -> { Current.organization }
config.around_tenant = ->(tenant, work) { Current.set(organization: tenant) { work.call } }   # if the resolver reads Current
```

From this deploy on, new conversations are stamped, reads are scoped, a direct thread is per tenant, and the
per-messager streams are named per tenant. Check:

- **Requests** have a tenant by the time chats' controllers run (they inherit from yours, so whatever sets
  `Current.organization` for your own screens sets it for the inbox).
- **Jobs of yours** that take a chats record `include Chats::TenantJob`; code in a console, a rake task or an
  importer wraps in `Chats.with_tenant(organization) { … }`. Staff tools that list across organizations wrap in
  `Chats.without_tenant { … }`, behind your staff authorization.
- **Views you ejected** subscribe through `Chats.stream_for`:
  `turbo_stream_from(*Chats.stream_for(chats_current_messager, :chats_inbox))` in the inbox,
  `…(viewer, :chats_dock)` in the dock, `turbo_stream_from(*Chats.stream_for(conversation))` in the thread.
  `chats_unread_badge` does it for you.
- **Writes happen as the record's own tenant.** Code that loads a chats record in one organization and changes
  it in another now raises `Chats::TenantError`; wrap deliberate cross-tenant maintenance in
  `Chats.without_tenant`. A moved conversation changes streams, so a thread open on it in the tenant it left
  stops receiving, and a job enqueued for it there raises (or is skipped, for chats' own broadcasts).
- **A `can_message` that only compared organizations** can go: `chat_tenant` is that check, enforced beside
  blocking. Keep it for what is policy *within* a tenant.

If the resolver is set and the migration hasn't run, the first chats query raises `Chats::ConfigurationError`
naming the generator, not a missing-attribute error.

### On a rolling deploy

While two releases overlap, the old one (no resolver) keeps writing conversations and messages with **no
tenant**, and the new one (resolver on) reads only its tenant's rows: what the old release writes after your
step 3 pass is invisible to the new release until something stamps it. A quiet hour does not close that; an
order does:

1. **Columns** (step 1), deployed and migrated on its own.
2. **Something that stamps whatever any release writes**, in place *before* the resolver is. The first host to
   turn this on (PostgreSQL, rolling deploys, conversations opened by a product gem) did it in the database, in
   the writer's own transaction, so it holds for a release that knows nothing about tenants: a `BEFORE INSERT`
   trigger on `chats_messages` that copies `tenant_type` / `tenant_id` from the message's conversation when it
   has none, and a trigger on its own table (the ticket that points at a conversation) that gives the
   conversation, and its messages, to the organization that owns it. Then the one-off stamp of the rows already
   there (step 3), run while holding both tables against writers
   (`LOCK TABLE chats_conversations, chats_messages IN SHARE ROW EXCLUSIVE MODE`: readers go on, a writer
   waits), so nothing is written between "what was there" and "what the triggers catch". If you have no
   database-side way to know a conversation's tenant, the alternative is to stop the old release before the new
   one serves, for this one deploy.
3. **The resolver** (step 4), in the release that follows or in the same one, after its migrations.
4. **Once no container of the old release runs**, count `Chats.without_tenant { Chats::Conversation.where(tenant_id: nil).count }`
   (and the same for messages) and run the step 3 pass once more over whatever is left.

Two things a stamp made in SQL does not do, which `move_to_tenant!` does. It leaves a direct thread's
`direct_key` without its tenant, so `chat_with` for that pair opens a second thread: stamp direct threads people
find through `chat_with` with `move_to_tenant!`, or follow the SQL with
`Chats.with_tenant(conversation.tenant) { conversation.reindex_direct_key! }`. (A conversation reached through
its subject or through a product gem's own row, as a support ticket's is, is not looked up by key.) And it
checks nobody's `chat_tenant`.

Rolling the release back is then safe at any point: the old release ignores the columns, and its writes are
stamped all the same.

### 5. Row-level security (optional, PostgreSQL)

The README has the four policies. Order matters: the rows with no tenant are invisible under them, so finish
step 3 first, make `config.around_tenant` set the session variable the policies compare, and remember that a
superuser and the tables' owner bypass policies (`FORCE ROW LEVEL SECURITY` covers the owner). On a rolling
deploy, put the policies on with the triggers of the section above, and let them admit rows with no tenant
(`OR tenant_id IS NULL`) until the old release is gone; a later migration removes the exception. The seat and
reaction policies name the tenant inside their `EXISTS`, so a read-only policy you add to conversations or
messages later (a staff view) opens no write to them.

### Rolling back

Set `config.tenant = nil` and everything reads as before, tenant columns ignored. One thing does not undo
itself: a direct thread created or moved under tenancy has the tenant in its `direct_key`, so with tenancy off
`chat_with` would open a new thread for that pair instead of finding it. `move_to_tenant!(nil)` over the
tenanted conversations restores the plain keys, whoever their participants and subject belong to (the way out
asks nothing of `chat_tenant`), and fails, moving nothing, only for a pair that has a thread in two tenants:
which of the two is "the" thread is yours to decide. Rolling the migration back drops the four columns
and two indexes; it never touches a row.

## Product gems on chats

A gem that builds on chats (support_desk) needs no change to keep working: every method here is additive, and
`Chats.with_tenant` / `Chats.without_tenant` are plain yields in an app without tenancy, so a product gem can
call them unconditionally. To take part in a host's tenancy it only has to say which tenant its messagers and
subjects belong to (`chat_tenant` on its desk and its ticket), and include `Chats::TenantJob` in the jobs that
take chats records.
