defmodule Samen.Web.TenantRoleChatTest do
  @moduledoc """
  ADR-045 §4.4 residual (the `:member` default), Chat: the inbox and the room act with the role the signed-in person's
  ACTIVE membership resolves to (`Samen.Web.TenantActor`), never `Mount.scope/2`'s fixed `:member`.

  Driven with a REAL spine login (`POST /login`) and the REAL tenant gate (`Samen.WebTest.RoleHarness`). Every refusal is
  paired with a positive control.

  Role choice: reading the inbox and a room, starting a conversation
  and posting a message are a member's; flipping the org-wide identity disclosure is an admin's (the kernel says so:
  `ChatDisclosureSetting` writes are `RoleAtLeast :admin`), and the handler checks it itself.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.Chat.{ThreadLive, ThreadsLive}
  alias Samen.WebTest.RoleHarness, as: H
  alias Samen.WebTest.SpineAccounts

  setup do
    ctx = H.setup_accounts()
    chat = Seeds.seed_chat(ctx.org_id, disclosure_mode: :masked)
    Map.put(ctx, :chat, chat)
  end

  defp html(view, socket), do: render_html(view, socket.assigns)

  defp threads(org_id) do
    Samen.Scopes.Chat.ChatThread
    |> Ash.Query.ensure_selected([:org_id, :subject])
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.org_id == org_id))
  end

  defp message_count(thread_id) do
    Samen.Scopes.Chat.ChatMessage
    |> Ash.Query.ensure_selected([:thread_id])
    |> Ash.read!(authorize?: false)
    |> Enum.count(&(&1.thread_id == thread_id))
  end

  defp disclosure_on?(org_id) do
    Samen.Scopes.Chat.ChatDisclosureSetting
    |> Ash.Query.ensure_selected([:org_id, :expose_identity_to_support])
    |> Ash.read!(authorize?: false)
    |> Enum.any?(&(&1.org_id == org_id and &1.expose_identity_to_support))
  end

  defp inbox(login, ctx), do: H.live_socket(login, ThreadsLive, "/chat", ctx.org_id)
  defp room(login, ctx), do: H.live_socket(login, ThreadLive, "/chat/:id", ctx.org_id, %{"id" => ctx.chat.thread.id})

  test "both pages act with the RESOLVED role, not :member, and every role from member up reads", ctx do
    for role <- [:member, :admin, :owner] do
      login = H.log_in(Map.fetch!(ctx, role))

      for socket <- [inbox(login, ctx), room(login, ctx)] do
        assert socket.assigns.actor_state == :ok
        assert socket.assigns.acting_scope.actor.role == role
        assert socket.assigns.acting_scope.actor.resolved == true
      end

      assert html(ThreadsLive, inbox(login, ctx)) =~ "Rate confirmation for load #4471", "#{role}: the inbox is open from member up"
      assert html(ThreadLive, room(login, ctx)) =~ "Rate confirmation for load #4471", "#{role}: the room is open from member up"
    end
  end

  test "RED: a viewer's pages are the state that names the role they need, with nothing read; CONTROL: a member's are not", ctx do
    viewer = H.log_in(ctx.viewer)

    for {view, socket} <- [{ThreadsLive, inbox(viewer, ctx)}, {ThreadLive, room(viewer, ctx)}] do
      assert socket.assigns.actor_state == :below_role
      assert socket.assigns.acting_scope == nil
      out = html(view, socket)
      assert out =~ ~s(id="actor-below-role")
      assert out =~ "needs at least the member role"
      refute out =~ "Rate confirmation for load #4471"
    end

    member = H.log_in(ctx.member)
    for {view, socket} <- [{ThreadsLive, inbox(member, ctx)}, {ThreadLive, room(member, ctx)}], do: refute(html(view, socket) =~ ~s(id="actor-below-role"))
  end

  test "a viewer's crafted new_conversation creates nothing and the form is not offered; a member's does", ctx do
    viewer = inbox(H.log_in(ctx.viewer), ctx)
    assert viewer.assigns.can_write == false
    refute html(ThreadsLive, viewer) =~ ~s(id="new-conversation-form")

    before = length(threads(ctx.org_id))
    H.event(ThreadsLive, "new_conversation", %{"subject" => "Viewer thread"}, viewer)
    assert length(threads(ctx.org_id)) == before

    member = inbox(H.log_in(ctx.member), ctx)
    assert html(ThreadsLive, member) =~ ~s(id="new-conversation-form")
    H.event(ThreadsLive, "new_conversation", %{"subject" => "Member thread"}, member)
    assert Enum.any?(threads(ctx.org_id), &(&1.subject == "Member thread"))
  end

  test "CHATLENGTH a message of 4,000 characters is sent, one more is refused with the reason and not stored", ctx do
    socket = room(H.log_in(ctx.member), ctx)
    assert html(ThreadLive, socket) =~ ~s(maxlength="4000")
    before = message_count(ctx.chat.thread.id)

    socket = H.event(ThreadLive, "send", %{"body" => String.duplicate("é", 4_001)}, socket)
    assert message_count(ctx.chat.thread.id) == before
    assert Phoenix.Flash.get(socket.assigns.flash, :error) =~ "A message can have 4000 characters."

    H.event(ThreadLive, "send", %{"body" => String.duplicate("é", 4_000)}, socket)
    assert message_count(ctx.chat.thread.id) == before + 1
  end

  test "CHATEMPTIED the box is a new one after a message that was sent, and the same one after a refusal", ctx do
    socket = room(H.log_in(ctx.member), ctx)
    assert html(ThreadLive, socket) =~ ~s(id="chat-body-0")

    refused = H.event(ThreadLive, "send", %{"body" => String.duplicate("a", 4_001)}, socket)
    assert html(ThreadLive, refused) =~ ~s(id="chat-body-0")

    sent = H.event(ThreadLive, "send", %{"body" => "Hello"}, socket)
    assert html(ThreadLive, sent) =~ ~s(id="chat-body-1")
  end

  test "CHATONLINE nobody is shown as online, because the page does not know who is there", ctx do
    page = html(ThreadLive, room(H.log_in(ctx.member), ctx))
    assert page =~ ~s(class="chat-roster-row")
    refute page =~ "chat-roster-dot"

    import Phoenix.LiveViewTest, only: [render_component: 2]
    people = [%{id: "a", party: :tenant, handle: "ada", full_name: nil}, %{id: "b", party: :operator, handle: "bo", full_name: nil}]
    roster = render_component(&Samen.Web.Chat.Components.presence_roster/1, participants: people, online_ids: ["b"])
    assert roster |> String.split("chat-roster-dot online") |> length() == 2
  end

  test "the org-wide disclosure flip is an admin's: a member's and a viewer's crafted event changes nothing, an admin's does", ctx do
    for role <- [:viewer, :member] do
      socket = inbox(H.log_in(Map.fetch!(ctx, role)), ctx)
      assert socket.assigns.can_admin == false
      refute html(ThreadsLive, socket) =~ ~s(id="disclosure-form")

      socket = H.event(ThreadsLive, "toggle_disclosure", %{"expose_identity" => "on"}, socket)
      if role == :member, do: assert(socket.assigns.flash_note =~ "admin only")
      refute disclosure_on?(ctx.org_id), "#{role} flipped org-wide identity disclosure"
    end

    admin = inbox(H.log_in(ctx.admin), ctx)
    assert html(ThreadsLive, admin) =~ ~s(id="disclosure-form")
    H.event(ThreadsLive, "toggle_disclosure", %{"expose_identity" => "on"}, admin)
    assert disclosure_on?(ctx.org_id)
  end

  test "posting in a room is a member's: a viewer's crafted send posts nothing, a member's does", ctx do
    thread_id = ctx.chat.thread.id
    before = message_count(thread_id)

    viewer = room(H.log_in(ctx.viewer), ctx)
    assert viewer.assigns.can_write == false
    refute html(ThreadLive, viewer) =~ ~s(id="chat-composer")

    viewer = H.event(ThreadLive, "send", %{"body" => "viewer says hi"}, viewer)
    assert viewer.assigns.actor_state == :below_role
    assert message_count(thread_id) == before

    # ... and the room asks by itself, also for a page that already holds the viewer's scope
    {:ok, scope} = Samen.Web.TenantActor.socket_scope(viewer, ctx.org_id)
    held = room(H.log_in(ctx.member), ctx) |> Phoenix.Component.assign(:acting_scope, scope)
    held = H.event(ThreadLive, "send", %{"body" => "viewer says hi"}, held)
    assert held.assigns.flash["error"] =~ "Your role can't post in this conversation"
    assert message_count(thread_id) == before

    member = room(H.log_in(ctx.member), ctx)
    assert html(ThreadLive, member) =~ ~s(id="chat-composer")
    H.event(ThreadLive, "send", %{"body" => "member says hi"}, member)
    assert message_count(thread_id) == before + 1
  end

  test "a closed conversation says so and offers no composer; a send from a page still open is answered with that sentence", ctx do
    thread_id = ctx.chat.thread.id
    login = H.log_in(ctx.member)
    before = message_count(thread_id)
    open = room(login, ctx)
    assert html(ThreadLive, open) =~ ~s(id="chat-composer")
    refute html(ThreadLive, open) =~ ~s(id="conversation-closed")

    set = fn status -> ctx.chat.thread |> Ash.Changeset.for_update(:update, %{status: status}, authorize?: false) |> Ash.update!() end
    set.(:closed)

    told = H.event(ThreadLive, "send", %{"body" => "one more"}, open)
    assert told.assigns.flash["error"] == "This conversation is closed, so it takes no new messages. Reopen it first."
    assert message_count(thread_id) == before

    page = html(ThreadLive, room(login, ctx))
    assert page =~ ~s(id="conversation-closed")
    assert page =~ "This conversation is closed, so it takes no new messages."
    refute page =~ ~s(id="chat-composer")

    ctx.chat.thread |> Ash.reload!(authorize?: false) |> Ash.Changeset.for_update(:update, %{status: :open}, authorize?: false) |> Ash.update!()
    H.event(ThreadLive, "send", %{"body" => "again"}, room(login, ctx))
    assert message_count(thread_id) == before + 1
  end

  defp status(ctx), do: Ash.reload!(ctx.chat.thread, authorize?: false).status

  defp audited(ctx) do
    for %{event_type: "conversation_" <> _ = type} = event <- Samen.AuditEvent.for_subject(Repo, ctx.chat.thread.id) |> Enum.sort_by(& &1.occurred_at, DateTime), do: {type, event.actor_id}
  end

  test "a member, an admin and an owner close a conversation after a confirm and reopen it, and each is in the audit chain with the person", ctx do
    # a change of something else is no closing
    ctx.chat.thread |> Ash.Changeset.for_update(:update, %{subject: "Rate confirmation"}, authorize?: false) |> Ash.update!()
    assert audited(ctx) == []

    for role <- [:member, :admin, :owner] do
      page = room(H.log_in(Map.fetch!(ctx, role)), ctx)
      before = audited(ctx)
      shown = html(ThreadLive, page)
      assert [button] = Regex.run(~r/<button[^>]*id="close-conversation"[^>]*>/, shown)
      assert button =~ ~s(data-confirm="Close this conversation? Nobody can write in it until somebody reopens it.")
      refute shown =~ ~s(id="reopen-conversation")

      closed = H.event(ThreadLive, "close_conversation", %{}, page)
      assert status(ctx) == :closed
      shown = html(ThreadLive, closed)
      assert shown =~ ~s(id="conversation-closed")
      assert shown =~ ~s(id="reopen-conversation")
      refute shown =~ ~s(id="close-conversation")
      refute shown =~ ~s(id="chat-composer")

      # a second press, from a page that still shows it open, changes and records nothing
      H.event(ThreadLive, "close_conversation", %{}, page)

      open = H.event(ThreadLive, "reopen_conversation", %{}, closed)
      assert status(ctx) == :open
      assert html(ThreadLive, open) =~ ~s(id="chat-composer")

      actor = to_string(page.assigns.acting_scope.actor.id)
      assert audited(ctx) -- before == [{"conversation_closed", actor}, {"conversation_reopened", actor}]
    end
  end

  test "RED: a viewer closes and reopens nothing, also from a page that holds the viewer's scope; CONTROL: a member does", ctx do
    viewer = room(H.log_in(ctx.viewer), ctx)
    refute html(ThreadLive, viewer) =~ ~s(id="close-conversation")
    refused = H.event(ThreadLive, "close_conversation", %{}, viewer)
    assert refused.assigns.actor_state == :below_role
    assert status(ctx) == :open

    {:ok, scope} = Samen.Web.TenantActor.socket_scope(viewer, ctx.org_id)
    held = room(H.log_in(ctx.member), ctx) |> Phoenix.Component.assign(:acting_scope, scope)
    told = H.event(ThreadLive, "close_conversation", %{}, held)
    assert told.assigns.flash["error"] == "You don't have permission to close this conversation."
    assert status(ctx) == :open

    # the action asks by itself, whatever the page thinks
    mount = held.assigns.samen_mount
    assert {:error, _} = Samen.Web.Chat.set_status(mount, scope, ctx.chat.thread.id, :closed)
    assert status(ctx) == :open
    assert audited(ctx) == []

    H.event(ThreadLive, "close_conversation", %{}, room(H.log_in(ctx.member), ctx))
    assert status(ctx) == :closed
  end

  defmodule NoAudit do
    @moduledoc false
    def query(_sql, _params \\ [], _opts \\ []), do: {:error, %DBConnection.ConnectionError{message: "no audit"}}
    def query!(_sql, _params \\ [], _opts \\ []), do: raise(DBConnection.ConnectionError, "no audit")
    def in_transaction?, do: true
  end

  test "a closing that cannot be recorded does not happen; CONTROL: with the audit chain it does", ctx do
    close = fn context -> ctx.chat.thread |> Ash.Changeset.for_update(:update, %{status: :closed}, authorize?: false, context: context) |> Ash.update() end
    {result, _log} = ExUnit.CaptureLog.with_log(fn -> close.(%{samen_audit_repo: NoAudit}) end)
    assert {:error, _} = result
    assert status(ctx) == :open
    assert {:ok, _} = close.(%{})
    assert status(ctx) == :closed
  end

  test "another page that shows the conversation learns that it was closed, and keeps its messages", ctx do
    start_supervised!({Phoenix.PubSub, name: Driftwood.PubSub})
    other = H.open_socket(H.log_in(ctx.admin), ThreadLive, "/chat/:id", ctx.org_id, %{"id" => ctx.chat.thread.id})
    :ok = Phoenix.PubSub.subscribe(Samen.Web.Chat.PubSub.server(other.assigns.samen_mount), Samen.Web.Chat.PubSub.topic(ctx.chat.thread.id))
    H.event(ThreadLive, "close_conversation", %{}, room(H.log_in(ctx.member), ctx))
    thread_id = ctx.chat.thread.id
    assert_received {:chat_thread, ^thread_id} = told

    assert other.assigns.thread.status == :open
    {:noreply, elsewhere} = ThreadLive.handle_info({:chat_thread, Ash.UUID.generate()}, other)
    assert elsewhere.assigns.thread.status == :open
    {:noreply, now} = ThreadLive.handle_info(told, other)
    assert now.assigns.thread.status == :closed
    assert now.assigns.messages == other.assigns.messages and now.assigns.messages != []

    SpineAccounts.suspend!(ctx.admin, ctx.org_id)
    {:noreply, refused} = ThreadLive.handle_info(told, other)
    assert refused.assigns.actor_state == :denied
    assert refused.assigns.messages == []
  end

  test "NAVIGATION: a suspended member's pages are the denied state: nothing is read, no event writes", ctx do
    login = H.log_in(ctx.member)
    sockets = [{ThreadsLive, "/chat", %{}, inbox(login, ctx)}, {ThreadLive, "/chat/:id", %{"id" => ctx.chat.thread.id}, room(login, ctx)}]

    for {view, _path, _extra, socket} <- sockets do
      assert html(view, socket) =~ "Rate confirmation for load #4471", "nothing to read while acting (vacuous control)"
    end

    SpineAccounts.suspend!(ctx.member, ctx.org_id)
    before = message_count(ctx.chat.thread.id)
    thread_count = length(threads(ctx.org_id))

    for {view, _path, extra, socket} <- sockets do
      refused = H.params(view, socket, extra)
      assert refused.assigns.actor_state == :denied
      assert refused.assigns.acting_scope == nil
      out = html(view, refused)
      assert out =~ ~s(id="actor-denied")
      refute out =~ "Rate confirmation for load #4471"
    end

    [{_, _, _, inbox_socket}, {_, _, _, room_socket}] = sockets
    refused_inbox = H.params(ThreadsLive, inbox_socket, %{})
    refused_room = H.params(ThreadLive, room_socket, %{"id" => ctx.chat.thread.id})
    H.event(ThreadsLive, "new_conversation", %{"subject" => "after suspension"}, refused_inbox)
    H.event(ThreadsLive, "toggle_disclosure", %{"expose_identity" => "on"}, refused_inbox)
    H.event(ThreadLive, "send", %{"body" => "after suspension"}, refused_room)
    assert length(threads(ctx.org_id)) == thread_count
    assert message_count(ctx.chat.thread.id) == before
    refute disclosure_on?(ctx.org_id)
  end

  test "a failed membership lookup is the UNAVAILABLE state, never an empty page", ctx do
    login = H.log_in(ctx.member)

    for {view, socket, extra} <- [
          {ThreadsLive, inbox(login, ctx) |> H.break_identity(), %{}},
          {ThreadLive, room(login, ctx) |> H.break_identity(), %{"id" => ctx.chat.thread.id}}
        ] do
      {refused, _log} = ExUnit.CaptureLog.with_log(fn -> H.params(view, socket, extra) end)
      assert refused.assigns.actor_state == :unavailable
      assert html(view, refused) =~ ~s(id="actor-unavailable")
      refute html(view, refused) =~ "Rate confirmation for load #4471"
    end
  end

  test "OPEN PAGE: a member demoted to viewer while the room is open posts nothing at the next event; an unchanged member does", ctx do
    thread_id = ctx.chat.thread.id
    before = message_count(thread_id)
    open = H.open_socket(H.log_in(ctx.member), ThreadLive, "/chat/:id", ctx.org_id, %{"id" => thread_id})
    assert open.assigns.can_write

    SpineAccounts.set_role!(ctx.member, ctx.org_id, :viewer)
    demoted = H.live_event(ThreadLive, "send", %{"body" => "demoted says hi"}, open)
    assert demoted.assigns.actor_state == :below_role
    assert demoted.assigns.messages == []
    refute html(ThreadLive, demoted) =~ "Rate confirmation for load #4471"
    refute demoted.assigns.can_write
    assert message_count(thread_id) == before

    SpineAccounts.set_role!(ctx.member, ctx.org_id, :member)
    fresh = H.open_socket(H.log_in(ctx.member), ThreadLive, "/chat/:id", ctx.org_id, %{"id" => thread_id})
    H.live_event(ThreadLive, "send", %{"body" => "member says hi"}, fresh)
    assert message_count(thread_id) == before + 1
  end

  test "OPEN PAGE: a member suspended while the room is open receives no further message", ctx do
    thread_id = ctx.chat.thread.id
    open = H.open_socket(H.log_in(ctx.member), ThreadLive, "/chat/:id", ctx.org_id, %{"id" => thread_id})

    envelope = Samen.Web.Chat.envelope(Seeds.append_chat_message(ctx.chat, ctx.org_id, "while acting"))
    {:noreply, delivered} = ThreadLive.handle_info({:chat_message, envelope}, open)
    assert Enum.any?(delivered.assigns.messages, &(&1.message.id == envelope.message_id)), "a delivery while acting is shown (vacuous control)"

    SpineAccounts.suspend!(ctx.member, ctx.org_id)
    envelope = Samen.Web.Chat.envelope(Seeds.append_chat_message(ctx.chat, ctx.org_id, "after the suspension"))
    {:noreply, refused} = ThreadLive.handle_info({:chat_message, envelope}, open)
    assert refused.assigns.actor_state == :denied
    assert refused.assigns.messages == []
    refute html(ThreadLive, refused) =~ "after the suspension"
  end
end
