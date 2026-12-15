defmodule Samen.Web.NotificationsInboxTest do
  @moduledoc """
  WS-A A4 UNIT 2 — the framework notifications inbox (`Samen.Web.Notifications.InboxLive`,
  design §2.4, ADR-016 §4) on the A2/A3 kit contract:

    * **List on the kit (AC-G2-5 render half):** notifications written by the KERNEL
      engine (`Samen.Notifications.Engine.notify/1`) render through `ListLive` +
      `list_view/1`; the empty state is the kit default.
    * **Bounded read (AC-G1-5 carry):** `Reads.notifications_page/3` passes the
      `Samen.Web.Reads.bounded!/4` lint — the inbox cannot re-introduce an unbounded
      `read!`.
    * **Unread badge (AC-G2-7):** `Reads.unread_count/2` feeds the `nav_item` `count`
      affordance (finally lit); `mark_read` decrements it; `mark_all_read` zeroes it.
      Anti-tautology: the badge value DISCRIMINATES (2 → 1 → 0 across the flow), so a
      hardwired badge cannot pass.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Notifications.Engine
  alias Samen.Web.Notifications.InboxLive
  alias Samen.Web.Notifications.Reads

  @body "INBOX-BODY-SENTINEL your invoice #INV-7 is ready."
  # The signed-in user: the inbox is the RECIPIENT'S own (policy: `recipient_id == actor.id`).
  @user "5e1f0000-0000-4000-8000-000000000001"
  @other_user "5e1f0000-0000-4000-8000-000000000002"

  # -- harness -------------------------------------------------------------------

  defp engine_opts do
    [
      notification_module: Samen.WebTest.Primitives.Notification,
      preference_module: Samen.WebTest.Primitives.NotificationPreference,
      repo: Samen.WebTest.Repo
    ]
  end

  defp notify!(org_id, overrides \\ %{}) do
    request =
      Map.merge(
        %{
          org_id: org_id,
          recipient_id: @user,
          event_type: "invoice.created",
          channel: :in_app,
          rendered_body: @body
        },
        overrides
      )

    {:ok, notification} = Engine.notify(request, engine_opts())
    notification
  end

  defp mount_socket(org_id, plane_opts \\ []) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, routed(build_mount(:notifications, plane_opts)))
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> Phoenix.Component.assign(:return_to, nil)
    |> Phoenix.Component.assign(:user_id, @user)
    |> InboxLive.load(org_id)
  end

  # A sidebar names what its page's router serves, so a page rendered by hand carries a router (a routed page gets it from
  # `Samen.Web.Live.assign_mount/2`).
  defp routed(mount), do: %{mount | labels: Map.put(mount.labels || %{}, :__router__, Samen.WebTest.AccountFooterRouter)}

  defp html(socket), do: render_html(InboxLive, socket.assigns)

  defp event(socket, name, params) do
    {:noreply, socket} = InboxLive.handle_event(name, params, socket)
    socket
  end

  # ---------------------------------------------------------------------------
  # Render — the kit list (AC-G2-5 render half) + empty state
  # ---------------------------------------------------------------------------

  test "the inbox renders engine-written notifications through the kit list_view" do
    org_id = Ash.UUID.generate()
    notify!(org_id, %{event_type: "invoice.created"})
    notify!(org_id, %{event_type: "sla.breach"})

    socket = mount_socket(org_id)
    rendered = html(socket)

    # The kit list is present with one row per notification.
    assert rendered =~ ~s(id="notifications")
    assert rendered =~ "invoice.created"
    assert rendered =~ "sla.breach"
    # The tenant plane reads its own body in the clear (MC-3 green half).
    assert rendered =~ "INBOX-BODY-SENTINEL"
    # Sortable kit headers (the A2 contract, not bespoke wiring).
    assert rendered =~ ~s(phx-click="sort")
    assert rendered =~ ~s(phx-change="filter")
  end

  test "zero notifications render the kit default empty state" do
    socket = mount_socket(Ash.UUID.generate())
    rendered = html(socket)

    assert rendered =~ "No notifications yet."
    assert rendered =~ "empty-state"
  end

  # ---------------------------------------------------------------------------
  # Bounded read (the AC-G1-5 lint carry — RP-G1-5's green half for this read)
  # ---------------------------------------------------------------------------

  test "notifications_page/3 is BOUNDED by construction (bounded!/4 lint passes)" do
    org_id = Ash.UUID.generate()
    for _ <- 1..5, do: notify!(org_id)

    mount = build_mount(:notifications)
    scope = Samen.Web.Settings.Reads.user_scope(mount, org_id, @user)

    # 5 rows > probe page size 2 — the lint would RAISE on an unbounded read.
    assert :ok = Samen.Web.Reads.bounded!(&Reads.notifications_page/3, mount, scope, page_size: 2)
  end

  # ---------------------------------------------------------------------------
  # Unread badge + mark-read (AC-G2-7 — discriminating counts, not a hardwired pass)
  # ---------------------------------------------------------------------------

  test "unread badge is fed by unread_count; mark_read decrements; mark_all_read zeroes" do
    org_id = Ash.UUID.generate()
    n1 = notify!(org_id)
    _n2 = notify!(org_id)

    socket = mount_socket(org_id)
    assert socket.assigns.unread_count == 2

    rendered = html(socket)
    # The panel count AND the sidebar nav_item badge (the `cnt` affordance) are lit.
    assert rendered =~ ~s(id="notifications-unread">2<)
    assert rendered =~ ~s(class="cnt">2<)
    assert rendered =~ ~s(phx-click="mark_read")
    assert rendered =~ ~s(id="mark-all-read")

    # Mark ONE read → the badge DECREMENTS (2 → 1) and read_at is persisted.
    socket = event(socket, "mark_read", %{"id" => n1.id})
    assert socket.assigns.unread_count == 1
    assert html(socket) =~ ~s(id="notifications-unread">1<)

    raw = Ash.get!(Samen.WebTest.Primitives.Notification, n1.id, authorize?: false)
    assert %DateTime{} = raw.read_at
    assert raw.status == :read

    # Mark ALL read → the badge zeroes and the affordance disappears.
    socket = event(socket, "mark_all_read", %{})
    assert socket.assigns.unread_count == 0
    rendered = html(socket)
    assert rendered =~ ~s(id="notifications-unread">0<)
    refute rendered =~ ~s(id="mark-all-read")
    refute rendered =~ "n-unread-dot"
  end

  test "a cross-org mark_read is refused (OrgScope): the foreign row is untouched" do
    org_id = Ash.UUID.generate()
    other_org = Ash.UUID.generate()
    foreign = notify!(other_org)

    socket = mount_socket(org_id)
    socket = event(socket, "mark_read", %{"id" => foreign.id})

    # No crash, no write: the foreign notification is still unread.
    raw = Ash.get!(Samen.WebTest.Primitives.Notification, foreign.id, authorize?: false)
    assert raw.read_at == nil
    assert socket.assigns.unread_count == 0
  end

  test "RED: the inbox shows, counts and marks only the signed-in user's own notifications" do
    org_id = Ash.UUID.generate()
    mine = notify!(org_id, %{rendered_body: "MINE-SENTINEL"})
    theirs = notify!(org_id, %{recipient_id: @other_user, rendered_body: "THEIRS-SENTINEL"})

    socket = mount_socket(org_id)
    rendered = html(socket)

    assert rendered =~ "MINE-SENTINEL"
    refute rendered =~ "THEIRS-SENTINEL"
    assert socket.assigns.unread_count == 1

    # marking the other user's notification, one by one or all at once, leaves it unread
    socket = event(socket, "mark_read", %{"id" => theirs.id})
    socket = event(socket, "mark_all_read", %{})

    assert Ash.get!(Samen.WebTest.Primitives.Notification, theirs.id, authorize?: false).read_at == nil
    # positive control: the same calls DID mark the user's own
    assert %DateTime{} = Ash.get!(Samen.WebTest.Primitives.Notification, mine.id, authorize?: false).read_at
    assert socket.assigns.unread_count == 0
  end

  test "a session that genuinely has NO user (the disarmed dev posture) sees only the org-addressed rows, and says so" do
    org_id = Ash.UUID.generate()
    notify!(org_id, %{recipient_id: @other_user, rendered_body: "USER-ADDRESSED-SENTINEL"})
    notify!(org_id, %{recipient_id: org_id, rendered_body: "ORG-ADDRESSED-SENTINEL"})

    socket =
      %Phoenix.LiveView.Socket{}
      |> Phoenix.Component.assign(:samen_mount, build_mount(:notifications, []))
      |> Phoenix.Component.assign(:samen_acting_as, false)
      |> Phoenix.Component.assign(:return_to, nil)
      |> Phoenix.Component.assign(:user_id, nil)
      |> InboxLive.load(org_id)

    refute html(socket) =~ "USER-ADDRESSED-SENTINEL"
    assert html(socket) =~ "ORG-ADDRESSED-SENTINEL"
    # it is not passed off as somebody's inbox: the page states that no user is signed in
    assert html(socket) =~ ~s(id="notifications-no-user")
    # ...and the signed-in user's page does not carry that note (positive control)
    refute html(mount_socket(org_id)) =~ ~s(id="notifications-no-user")
  end

  test "RED: a principal with no ACTIVE membership gets no access: nothing is read, nothing is marked" do
    org_id = Ash.UUID.generate()
    row = notify!(org_id, %{rendered_body: "DENIED-SENTINEL"})

    socket = mount_socket(org_id) |> Phoenix.Component.assign(:recipient_state, :denied) |> InboxLive.load(org_id)
    rendered = html(socket)

    refute rendered =~ "DENIED-SENTINEL"
    refute rendered =~ "No notifications yet."
    assert rendered =~ ~s(id="notifications-denied")

    socket = event(socket, "mark_read", %{"id" => row.id})
    event(socket, "mark_all_read", %{})
    assert Ash.get!(Samen.WebTest.Primitives.Notification, row.id, authorize?: false).read_at == nil

    # positive control: the same row, with the actor resolved, is shown
    assert html(mount_socket(org_id)) =~ "DENIED-SENTINEL"
  end

  test "RED: a realtime envelope for an org-addressed row, on a :denied or :unavailable socket, reads nothing and sets no count" do
    org_id = Ash.UUID.generate()
    row = notify!(org_id, %{recipient_id: org_id, rendered_body: "REALTIME-DENIED-SENTINEL"})

    for state <- [:denied, :unavailable] do
      socket =
        mount_socket(org_id)
        |> Phoenix.Component.assign(user_id: nil, user_role: nil, recipient_state: state)
        |> InboxLive.load(org_id)

      {:noreply, socket} = InboxLive.handle_info({:notification_created, %{id: row.id}}, socket)

      assert socket.assigns.unread_count == 0, "#{state}: the broker re-read leaked a count"
      assert socket.assigns.page.items == [], "#{state}: rows were read"
      rendered = html(socket)
      refute rendered =~ "REALTIME-DENIED-SENTINEL"
      refute rendered =~ ~s(id="mark-all-read")
    end

    # positive control: with the actor resolved to no user (:ok, the dev posture) the SAME envelope is counted
    ok_socket =
      mount_socket(org_id)
      |> Phoenix.Component.assign(user_id: nil, user_role: nil, recipient_state: :ok)
      |> InboxLive.load(org_id)

    {:noreply, ok_socket} = InboxLive.handle_info({:notification_created, %{id: row.id}}, ok_socket)
    assert ok_socket.assigns.unread_count == 1
  end

  test "RED: a FAILED actor lookup is an error state with a retry, never an empty inbox" do
    org_id = Ash.UUID.generate()
    notify!(org_id, %{rendered_body: "UNAVAILABLE-SENTINEL"})

    socket = mount_socket(org_id) |> Phoenix.Component.assign(:recipient_state, :unavailable) |> InboxLive.load(org_id)
    rendered = html(socket)

    assert rendered =~ ~s(id="notifications-unavailable")
    assert rendered =~ ~s(id="notifications-retry")
    refute rendered =~ "No notifications yet."
    refute rendered =~ "UNAVAILABLE-SENTINEL"
  end

  test "the scope acts with the RESOLVED role: a viewer does not see the org-addressed rows a member does" do
    org_id = Ash.UUID.generate()
    notify!(org_id, %{recipient_id: org_id, rendered_body: "ORG-WIDE-SENTINEL"})

    member = mount_socket(org_id) |> Phoenix.Component.assign(:user_role, :member) |> InboxLive.load(org_id)
    viewer = mount_socket(org_id) |> Phoenix.Component.assign(:user_role, :viewer) |> InboxLive.load(org_id)

    assert html(member) =~ "ORG-WIDE-SENTINEL"
    refute html(viewer) =~ "ORG-WIDE-SENTINEL"
  end

  # ---------------------------------------------------------------------------
  # Preference suppression rides through to the inbox (the UNIT 1 red path, seen
  # from the UI: a suppressed event type produces NO row to render).
  # ---------------------------------------------------------------------------

  test "a suppressed event type never reaches the inbox (no record, no row)" do
    org_id = Ash.UUID.generate()
    recipient_id = Ash.UUID.generate()

    Samen.WebTest.Primitives.NotificationPreference
    |> Ash.Changeset.for_create(:create, %{
      org_id: org_id,
      recipient_id: recipient_id,
      event_type: "digest.weekly",
      in_app_enabled: false
    })
    |> Ash.create!(authorize?: false)

    assert {:ok, :suppressed} =
             Engine.notify(
               %{
                 org_id: org_id,
                 recipient_id: recipient_id,
                 event_type: "digest.weekly",
                 channel: :in_app,
                 rendered_body: "SUPPRESSED-SENTINEL"
               },
               engine_opts()
             )

    rendered = html(mount_socket(org_id))
    refute rendered =~ "SUPPRESSED-SENTINEL"
    assert rendered =~ "No notifications yet."
  end
end
