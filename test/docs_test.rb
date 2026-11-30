# frozen_string_literal: true

require "test_helper"

# The README and the generated initializer are executable promises. These
# assertions are cheap and catch the two ways doc snippets rot: code that
# would raise where it is shown, and a documented contract drifting from the
# one the gem implements.
class DocsTest < ActiveSupport::TestCase
  README = File.expand_path("../README.md", __dir__)
  INITIALIZER = File.expand_path("../lib/generators/chats/templates/initializer.rb", __dir__)

  test "the messager_url snippets resolve routes the way a host actually can" do
    [README, INITIALIZER].each do |path|
      source = File.read(path)

      assert_includes source, "Rails.application.routes.url_helpers",
                      "#{File.basename(path)} must not imply url helpers are available on the initializer"
      assert_no_match(/config\.messager_url = ->\(messager\) \{ messager\.is_a\?/, source,
                      "#{File.basename(path)} still shows the raising is_a? one-liner")
    end
  end

  test "the README's messager_url snippet runs and returns a path" do
    alice = create_user(name: "Alice")
    desk = create_desk(name: "Support")

    # The exact lambda the README shows, with the host's own class check —
    # the one place that check legitimately lives.
    messager_url = lambda do |messager|
      routes = Rails.application.routes.url_helpers

      case messager
      when User then routes.test_login_path(messager) # a stand-in route the dummy has
      end
    end
    Chats.config.messager_url = messager_url

    assert_equal "/test_login.#{alice.id}", Chats.messager_url_for(alice)
    assert_nil Chats.messager_url_for(desk), "a headless messager has no profile"
  end

  test "the CHANGELOG recipe for silencing the deprecation actually works" do
    events = []

    # Exactly what the CHANGELOG tells a host with deprecation = :raise to do.
    Chats.deprecator.behavior = :raise
    Chats.deprecator.silence do
      Chats.config.notifier = ->(event, **) { events << event }
    end

    alice = create_user(name: "Alice")
    alice.message!(create_user(name: "Bob"), "hola!")

    assert_equal [:message_created], events
    assert_includes File.read(File.expand_path("../CHANGELOG.md", __dir__)), "Chats.deprecator.silence do"
  end

  test "every slot is documented in the README's table and in the generated initializer" do
    readme = File.read(README)
    initializer = File.read(INITIALIZER)

    Chats::EngineHelper::SLOTS.each do |slot|
      assert_includes readme, "| `#{slot}` |", "the README's slot table is missing #{slot}"
      assert_includes initializer, "app/views/chats/slots/_#{slot}.html.erb", "the initializer is missing #{slot}"
    end
  end

  test "the README's action examples are valid actions" do
    alice = create_user(name: "Alice")
    bob = create_user(name: "Bob")

    message = alice.message!(bob, "Let's play!", action: { label: "Join my room", url: "/play/abcd" })
    assert_equal({ label: "Join my room", url: "/play/abcd" }, message.action.to_h)

    note = message.conversation.post_system_message!("Ride cancelled",
                                                     action: { label: "Book another", url: "/rides/new" })
    assert note.action?
    assert_includes File.read(README), "## 🎯 Action buttons"
  end

  test "the docs name exactly the events config.notifier still receives" do
    legacy = Chats::Subscribers::LEGACY_NOTIFIER_EVENTS

    assert_equal %i[message_created conversation_read], legacy
    legacy.each do |event|
      assert_includes File.read(README), ":#{event}",
                      "the README must name the events the deprecated hook still gets"
    end
  end

  # --- Guests and tenants -----------------------------------------------------

  test "the README's guest snippet is the dummy's Visitor, and what it promises of one holds" do
    readme = File.read(README)
    assert_includes readme, "## 👤 Guests: messagers without an account"

    # The declaration the README shows is the one the suite's guest carries.
    assert_equal({ notifications: false, blockable: false, streams: false },
                 Visitor.chat_options.slice(:notifications, :blockable, :streams))

    visitor = create_visitor
    desk = create_desk(name: "Support")
    conversation = visitor.message!(desk, "Hi, is anyone there?", metadata: { "via" => "widget" }).conversation

    assert_equal "Visitor #{visitor.id}", Chats.display_name_for(visitor)
    assert conversation.typing!(by: visitor)
    assert_equal 0, conversation.participant_for(visitor).read!.unread_count
    assert_equal 0, conversation.unread_count_for(visitor)

    user = create_user(name: "Ana")
    visitor.chat_participations.each { |seat| seat.reseat!(user, messages: true) }
    visitor.reload.destroy!
    assert_equal [user], conversation.messages.map(&:sender)
    assert_equal conversation, user.chat_with(desk)
  end

  test "deleting a guest's conversations first, the way the README says, deletes them" do
    visitor = create_visitor
    visitor.message!(create_desk(name: "Support"), "hola")
    assert_includes File.read(README), "visitor.chats.direct.destroy_all"

    assert_difference -> { Chats::Conversation.count } => -1, -> { Chats::Message.count } => -1 do
      visitor.chats.direct.destroy_all
    end
  end

  test "every tenancy name the docs teach exists, in the README, the initializer and the upgrade note" do
    readme = File.read(README)
    initializer = File.read(INITIALIZER)
    note = File.read(File.expand_path("../docs/tenancy.md", __dir__))

    ["config.tenant = -> { Current.organization }",
     "config.around_tenant = ->(tenant, work) { Current.set(organization: tenant) { work.call } }"].each do |line|
      [readme, initializer, note].each { |source| assert_includes source, line }
    end
    ["rails generate chats:tenancy", "Chats.with_tenant(organization)", "Chats.without_tenant", "chat_tenant",
     "Chats::TenantJob"].each do |name|
      [readme, note].each { |source| assert_includes source, name }
    end
    assert_includes note, "move_to_tenant!"

    %i[with_tenant without_tenant current_tenant stream_for streams_for?].each do |method|
      assert_respond_to Chats, method
    end
    assert Chats::Configuration.new.respond_to?(:around_tenant=)
    assert_equal Chats::Tenancy::Job, Chats::TenantJob
    assert Chats::Conversation.method_defined?(:move_to_tenant!)
    assert Chats::Conversation.method_defined?(:typing!)
  end

  test "the README's around_tenant lambda has the shape the gem calls" do
    organization = create_organization
    current = Struct.new(:organization).new
    setter = lambda do |tenant, work|
      previous = current.organization
      current.organization = tenant
      work.call
    ensure
      current.organization = previous
    end
    with_tenancy(nil)
    Chats.config.tenant = -> { current.organization }
    Chats.config.around_tenant = setter

    assert_equal organization, Chats.with_tenant(organization) { Chats.config.tenant.call }
    assert_nil current.organization
  end

  test "the row-level security policies the README shows are the ones the suite applies" do
    readme = File.read(README).gsub("app.organization_id", "chats.tenant_id")
    require_relative "tenancy_rls_test"

    TenancyRlsTest::POLICIES.each do |table, rule|
      assert_includes readme, "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY;"
      assert_includes readme, "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY;"
      assert_includes readme, "CREATE POLICY #{table}_tenant ON #{table}\n  USING (#{rule})\n  WITH CHECK (#{rule});"
    end
  end

  test "the upgrade note gives the order that is safe on a rolling deploy, and a rollback that works" do
    note = File.read(File.expand_path("../docs/tenancy.md", __dir__))

    assert_includes note, "### On a rolling deploy"
    assert_operator note.index("Something that stamps whatever any release writes"), :<,
                    note.index("**The resolver** (step 4)")
    assert_includes note, "reindex_direct_key!"
    assert_no_match(/each step below is safe to deploy on its own/, note)

    # The rollback it gives: out of a tenant, whoever the participants belong to.
    acme = create_organization
    visitor = create_visitor(organization: acme)
    with_tenancy(acme)
    thread = visitor.chat_with(create_desk(name: "Support"))

    Chats.without_tenant { thread.move_to_tenant!(nil) }
    assert_nil thread.reload.tenant_id
  end
end
