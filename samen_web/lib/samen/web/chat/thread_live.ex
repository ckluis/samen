defmodule Samen.Web.Chat.ThreadLive do
  @moduledoc false
  # Framework Chat / room (ADR-012 §6.2) — the realtime conversation view. The SAME LiveView
  # renders the tenant plane (own data, clear) and the operator-desk plane (impersonation over a
  # tenant org, masked) — the two-plane thesis, extended to chat.
  #
  # ## The realtime + masking flow (masking BY CONSTRUCTION)
  #
  #   * `mount/3` (connected): `subscribe` to the thread topic, `Presence.track` self (party +
  #     handle — non-PII), load messages (PII-resolved for THIS viewer) + participants
  #     (identity-resolved per the 3-state model) + pre-resolve each message's refs into unfurl
  #     cards (per viewer).
  #   * `handle_event "send"`: parse refs on the PLAINTEXT → persist via Ash (vault + org-scope) →
  #     broadcast an ID-ONLY envelope. The sender appends optimistically (its own scope).
  #   * `handle_info {:chat_message, envelope}`: re-read the message for THIS viewer's scope →
  #     resolve its refs into per-viewer cards → append. A tenant subscriber gets the clear body;
  #     an operator subscriber gets `••••` — from the SAME broadcast, because the envelope carries
  #     the id, never the body (§3.2, red path 3).
  #
  # Every rendered PII value is the resolver's ALREADY-RESOLVED field; this LiveView has NO
  # unmasking branch and NEVER calls the vault.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Chat.Components
  import Samen.Web.CRM.Live, only: [assign_mount: 2]

  alias Samen.Scopes.Chat.OpenThread
  alias Samen.Web.Chat
  alias Samen.Web.Chat.{Identity, PubSub, Reads}
  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.Operator.Impersonation
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  # Characters of one message.
  @longest_message 4_000

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      |> assign_mount(session)
      |> maybe_assign_operator_identity(session, params)

    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    thread_id = Map.get(params, "id")

    socket = load(assign(socket, org_id: org_id, thread_id: thread_id), org_id, thread_id)

    # S13 — subscribe to the thread topic ONLY after the T153 gate has PASSED (not before, as
    # the mount used to). An unauthorized operator socket is never subscribed in the first
    # place, so it cannot be delivered to; the delivery/send handlers below re-run the gate
    # too, so a session that lapses mid-flight is cut off even on an already-subscribed socket.
    if connected?(socket) and is_binary(thread_id) and delivery_authorized?(socket) do
      PubSub.subscribe(socket.assigns.samen_mount, thread_id)
    end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    org_id = Samen.Web.CurrentOrg.requested_org(socket, params)
    thread_id = Map.get(params, "id") || socket.assigns.thread_id
    {:noreply, load(assign(socket, org_id: org_id, thread_id: thread_id), org_id, thread_id)}
  end

  @doc false
  def load(socket, nil, _thread_id), do: socket |> assign_empty() |> assign_no_actor()
  def load(socket, _org_id, nil), do: socket |> assign_empty() |> assign_no_actor()

  def load(socket, org_id, thread_id) do
    mount = socket.assigns.samen_mount
    socket = ensure_actor_defaults(socket)

    # T153 — the room is tenant chat CONTENT (message bodies + participant identities). On the
    # OPERATOR desk-chat plane, resolving a SPECIFIC tenant's conversation is the per-tenant
    # drill-in: it now requires a real, audited `Samen.Impersonation` session for THIS org
    # (deny-on-read), same accountability gate the other drill-ins carry (T150). Tenant: not gated.
    case gate(socket, mount, org_id) do
      :out_of_scope ->
        socket
        |> assign_empty()
        |> assign(org_id: org_id, thread_id: thread_id, impersonation: :out_of_scope, session_info: nil, open_error: nil)

      :denied ->
        socket
        |> assign_empty()
        |> assign(org_id: org_id, thread_id: thread_id, impersonation: :denied, session_info: nil, open_error: nil)

      :unavailable ->
        socket
        |> assign_empty()
        |> assign(org_id: org_id, thread_id: thread_id, impersonation: :unavailable, session_info: nil, open_error: nil)

      {:ok, session_info} ->
        case acting(socket, mount, org_id) do
          {:ok, socket, scope} -> load_for(socket, mount, org_id, thread_id, scope, session_info)
          {:refused, socket} -> load_refused(socket, org_id, thread_id)
        end
    end
  end

  # WHO acts. On the TENANT plane: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`; a denial or a failed lookup is a STATE of the page and nothing is read. The
  # OPERATOR desk plane has no membership: its reads run as the plane's own scope behind the impersonation gate above, and
  # it offers no write control (`can_write` false).
  defp acting(socket, mount, org_id) do
    if operator_plane?(mount) do
      # The session can close between the gate above and this read: that is a refusal, not a crash.
      case TenantActor.scope(mount, org_id, {:operator, gate_operator_id(socket)}) do
        {:ok, scope} ->
          {:ok, assign(socket, acting_scope: scope, actor_state: :ok, can_write: false, can_admin: false), scope}

        refused ->
          state = if refused == :denied, do: :denied, else: :unavailable
          {:refused, assign(socket, acting_scope: nil, actor_state: state, can_write: false, can_admin: false)}
      end
    else
      case TenantActor.assign_actor(socket, org_id, needs: :member) do
        {:ok, socket} -> {:ok, socket, socket.assigns.acting_scope}
        {:refused, socket} -> {:refused, socket}
      end
    end
  end

  defp ensure_actor_defaults(socket) do
    socket
    |> assign_new(:acting_scope, fn -> nil end)
    |> assign_new(:actor_state, fn -> :ok end)
    |> assign_new(:can_write, fn -> false end)
    |> assign_new(:can_admin, fn -> false end)
    |> assign_new(:sent, fn -> 0 end)
  end

  defp assign_no_actor(socket), do: assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, thread_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.thread_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _, thread_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id, socket.assigns.thread_id)

  defp load_refused(socket, org_id, thread_id) do
    socket
    |> assign_empty()
    |> assign(org_id: org_id, thread_id: thread_id)
  end

  defp load_for(socket, mount, org_id, thread_id, scope, session_info) do
    # A FAILED thread read is the error state (retry), never "Conversation not available.";
    # participants and messages each fail on their own (`section_errors`).
    case Reads.get_thread_result(mount, scope, thread_id) do
      {:ok, thread} ->
        participants_result = Reads.participants_result(mount, scope, thread_id)
        messages_result = Reads.messages_window_result(mount, scope, thread_id)
        participants = Guard.value(participants_result, [])
        resolved_participants = Identity.resolve_participants(mount, scope, thread, participants)
        {messages, earlier_hidden} = Guard.value(messages_result, {[], false})

        assign(socket,
          no_thread: false,
          load_error: nil,
          section_errors:
            for(
              {key, result} <- [participants: participants_result, messages: messages_result],
              Guard.unavailable?(result),
              do: key
            ),
          org_id: org_id,
          thread_id: thread_id,
          thread: thread,
          participants: resolved_participants,
          handles: handle_map(participants),
          messages: attach_cards(mount, scope, messages),
          earlier_hidden: earlier_hidden,
          composer: "",
          impersonation: ok_state(mount),
          session_info: session_info,
          open_error: nil
        )

      {:error, :not_found} ->
        assign(assign_empty(socket), org_id: org_id, thread_id: thread_id)

      {:error, :unavailable} ->
        assign(assign_empty(socket), org_id: org_id, thread_id: thread_id, load_error: Guard.message())
    end
  end

  # The gate for the shared chat room: TENANT plane never gated (`{:ok, nil}`); OPERATOR plane
  # consults `Samen.Web.Operator.Impersonation.gate/2` keyed on the RESOLVED tenant org.
  defp gate(socket, mount, org_id) do
    if operator_plane?(mount) do
      case Impersonation.gate_socket(socket, gate_operator_id(socket), org_id) do
        {:ok, _actor, info} -> {:ok, info}
        :out_of_scope -> :out_of_scope
        :denied -> :denied
        :unavailable -> :unavailable
      end
    else
      {:ok, nil}
    end
  end

  defp ok_state(mount), do: if(operator_plane?(mount), do: :active, else: :tenant)

  # S13 — the ONE chokepoint the realtime SUBSCRIBE, the message DELIVERY, and the SEND paths
  # all consult: the SAME `gate/3` `load/*` runs, re-evaluated per call so an expired/revoked
  # operator session denies mid-flight. `true` only when the gate PASSES (tenant plane is never
  # gated → always true; operator plane requires an active, in-scope impersonation session).
  defp delivery_authorized?(socket) do
    mount = socket.assigns[:samen_mount]

    case gate(socket, mount, socket.assigns[:org_id]) do
      {:ok, _info} -> socket.assigns[:actor_state] in [nil, :ok]
      _ -> false
    end
  end

  # T153 — on the OPERATOR desk-chat plane, resolve the acting operator identity the gate keys on.
  defp maybe_assign_operator_identity(socket, session, params) do
    if operator_plane?(socket.assigns[:samen_mount]) do
      Impersonation.assign_identity(socket, session, params)
    else
      socket
    end
  end

  # ---------------------------------------------------------------------------
  # SEND — parse refs on plaintext → persist (vault) → broadcast id-only
  # ---------------------------------------------------------------------------
  # The kit error state's "Try again" (a failed thread / messages / participants read).
  @impl true
  TenantActor.refuse_events(["send", "close_conversation", "reopen_conversation"])

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.thread_id)}

  def handle_event("send", %{"body" => body}, socket) when is_binary(body) and body != "" do
    if String.length(body) > @longest_message do
      {:noreply, put_flash(socket, :error, gettext("A message can have %{count} characters. Yours is longer, so it wasn't sent.", count: @longest_message))}
    else
      send_message(socket, body)
    end
  end

  def handle_event("send", _params, socket), do: {:noreply, socket}

  # Closing and reopening are the tenant's: `can_write` is false on the operator plane, whose session reads.
  def handle_event("close_conversation", _params, socket), do: {:noreply, set_status(socket, :closed)}
  def handle_event("reopen_conversation", _params, socket), do: {:noreply, set_status(socket, :open)}

  # T153 — the open-session-with-reason affordance the OPERATOR denied state renders.
  def handle_event("open_session", %{"reason" => reason}, socket) do
    org_id = socket.assigns[:org_id]
    operator_id = gate_operator_id(socket)

    # R-B: a scoped-out operator can never mint a session (§16.4a) — refuse before open even on
    # a crafted submit. Inert when no product scope is configured.
    if Impersonation.scope_ok?(socket, operator_id, org_id) do
      case Impersonation.open(operator_id, socket.assigns[:samen_operator_role], org_id, reason) do
        {:ok, _session} -> {:noreply, load(socket, org_id, socket.assigns[:thread_id])}
        {:error, why} -> {:noreply, assign(socket, open_error: open_error_copy(why))}
      end
    else
      {:noreply, load(socket, org_id, socket.assigns[:thread_id])}
    end
  end

  defp send_message(socket, body) do
    mount = socket.assigns.samen_mount
    scope = socket.assigns.acting_scope
    party = plane_party(mount)

    # S13 — the gate conjunct here is DEFENSE-IN-DEPTH behind `Samen.Pii.WriteGuard`: every
    # operator-plane chat post is already refused at the vault write chokepoint (MC-1 /
    # ADR-016 L1, `samen_core/test/pii_write_guard_test.exs`) regardless of session state,
    # so removing this line changes no outcome on this edge today. It stays so the send path
    # shares the ONE delivery chokepoint with subscribe + handle_info (and denies at the
    # door if a future change ever makes an operator-plane post writable). Do NOT add a
    # red-path test asserting "a lapsed session cannot post" — it cannot go red while
    # WriteGuard stands (anti-tautology; see chat_thread_subscribe_gate_test.exs moduledoc).
    with true <- delivery_authorized?(socket),
         {:member, true} <- {:member, TenantActor.member?(socket)},
         {:ok, participant_id} <- self_participant_id(socket, party),
         {:ok, message} <-
           Guard.write(:chat_post_message, scope, fn ->
             Chat.post_message(mount, scope, %{
               org_id: socket.assigns.org_id,
               thread_id: socket.assigns.thread_id,
               participant_id: participant_id,
               sender_party: party,
               body: body
             })
           end) do
      # Optimistically append for the sender (its own scope). Remote subscribers get the
      # broadcast → handle_info re-read.
      {:noreply, socket |> append_message(mount, scope, message) |> update(:sent, &(&1 + 1))}
    else
      # A refused / failed post tells the sender (flash group) — never a silently dropped message —
      # and each cause gets its OWN true copy: a lapsed gate, a participants outage, a genuine
      # non-participant, a write denial and a write outage are five different facts.
      {:member, false} ->
        {:noreply, put_flash(socket, :error, gettext("Your role can't post in this conversation, so your message wasn't sent."))}

      false ->
        {:noreply, put_flash(socket, :error, gettext("This conversation is no longer open to you, so your message wasn't sent. Reload to continue."))}

      :error ->
        {:noreply, put_flash(socket, :error, no_participant_copy(socket))}

      {:error, :unavailable} ->
        {:noreply, put_flash(socket, :error, gettext("Your message wasn't sent. Nothing was posted — try again."))}

      # A denial (e.g. the operator-plane vault WriteGuard refusing a chat post): retrying will not help.
      {:error, denied} when denied == :forbidden or is_struct(denied, Ash.Error.Forbidden) ->
        {:noreply, put_flash(socket, :error, gettext("You're not allowed to post in this conversation, so your message wasn't sent."))}

      # The operator plane can never write a chat body: `Samen.Pii.WriteGuard` (MC-1 / L1) refuses it at
      # the vault write chokepoint as an `Invalid` changeset error. That is a structural fact about the
      # plane, so any `Invalid` post on the operator plane is a denial — decided by plane, not by text.
      {:error, %Ash.Error.Invalid{} = error} ->
        copy =
          cond do
            operator_plane?(socket.assigns.samen_mount) ->
              gettext("Operator sessions can't post chat messages (the conversation is masked to you), so your message wasn't sent.")

            OpenThread.refused?(error) ->
              OpenThread.message()

            true ->
              gettext("Your message wasn't sent. Nothing was posted — check it and try again.")
          end

        {:noreply, put_flash(socket, :error, copy)}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Your message wasn't sent. Nothing was posted — check it and try again."))}
    end
  end

  defp set_status(socket, status) do
    %{samen_mount: mount, acting_scope: scope, thread_id: thread_id} = socket.assigns
    what = if status == :closed, do: gettext("close this conversation"), else: gettext("reopen this conversation")

    with true <- socket.assigns.can_write and TenantActor.member?(socket),
         {:ok, _thread} <- Guard.write(:chat_set_status, scope, fn -> Chat.set_status(mount, scope, thread_id, status) end) do
      reread_thread(socket)
    else
      {:error, reason} when reason != :forbidden and not is_struct(reason, Ash.Error.Forbidden) -> put_flash(socket, :error, Guard.write_copy(:unavailable, what))
      _denied -> put_flash(socket, :error, Guard.write_copy(:forbidden, what))
    end
  end

  # The conversation's own row, read again as this viewer. What the page holds of its messages stays.
  defp reread_thread(socket) do
    case Reads.get_thread_result(socket.assigns.samen_mount, socket.assigns.acting_scope, socket.assigns.thread_id) do
      {:ok, thread} -> assign(socket, thread: thread)
      {:error, _reason} -> put_flash(socket, :error, gettext("The conversation has changed. Reload to see it as it is now."))
    end
  end

  # No self participant resolved: either the participants READ failed (an outage — we cannot say
  # whether the viewer may post) or the viewer genuinely is not a participant.
  defp no_participant_copy(socket) do
    if :participants in Map.get(socket.assigns, :section_errors, []),
      do: gettext("We couldn't check who is in this conversation right now. Your message wasn't sent — try again."),
      else: gettext("You can't post in this conversation right now.")
  end

  defp open_error_copy(:reason_required), do: gettext("A reason for access is required.")
  defp open_error_copy(:not_authorized), do: gettext("Your operator role may not open an impersonation session.")
  defp open_error_copy({:pii_shaped_reason, _}), do: gettext("The reason must name the ticket, not the person.")
  defp open_error_copy(_), do: gettext("The impersonation session could not be opened.")

  # ---------------------------------------------------------------------------
  # REALTIME — the id-only broadcast re-read per THIS viewer's plane (§3.2)
  # ---------------------------------------------------------------------------
  @impl true
  def handle_info({:chat_message, envelope}, socket) do
    mount = socket.assigns.samen_mount

    # Who acts is resolved again on every delivery (tenant plane): a person suspended while the room is open is the
    # refused state, and receives nothing.
    case current_actor(socket, mount) do
      {:ok, socket} -> deliver(envelope, mount, socket.assigns.acting_scope, socket)
      {:refused, socket} -> {:noreply, actor_lost(socket)}
    end
  end

  # Somebody closed or reopened it.
  def handle_info({:chat_thread, thread_id}, socket) do
    case current_actor(socket, socket.assigns.samen_mount) do
      {:ok, socket} -> {:noreply, if(thread_id == socket.assigns.thread_id and socket.assigns.thread != nil and delivery_authorized?(socket), do: reread_thread(socket), else: socket)}
      {:refused, socket} -> {:noreply, actor_lost(socket)}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp current_actor(socket, mount) do
    if operator_plane?(mount) or is_nil(socket.assigns[:acting_scope]),
      do: {:ok, socket},
      else: TenantActor.assign_actor(socket, socket.assigns.org_id, needs: :member)
  end

  defp deliver(envelope, mount, scope, socket) do
    # S13 — re-run the T153 gate on EVERY delivery (impersonation.ex: "Rebuild this on EVERY
    # request … so an expired session — or a revoked assignment — denies mid-flight"). A socket
    # whose operator session has lapsed drops the broadcast instead of streaming it.
    if envelope.thread_id == socket.assigns.thread_id and delivery_authorized?(socket) do
      case Chat.read_broadcast(mount, scope, envelope) do
        {:ok, %{message: message, cards: cards}} ->
          {:noreply, push_message(socket, %{message: message, cards: cards})}

        :error ->
          {:noreply, socket}

        # The broadcast arrived but its re-read failed: say a message is missing, don't drop it.
        {:error, :unavailable} ->
          {:noreply, put_flash(socket, :error, gettext("A new message couldn't be loaded. Reload to see it."))}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="chat-room">
      <.app_shell>
        <:sidebar>
          <div class="side-min">
            <b>{CurrentOrg.name(@samen_mount, @org_id)}</b>
            <span>{gettext("Chat")}</span>
            <.account_footer mount={@samen_mount} org_id={@org_id} initials="C" />
          </div>
        </:sidebar>

        <%= cond do %>
          <% @actor_state in [:denied, :unavailable, :below_role] -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <.actor_refused state={@actor_state} title={gettext("Chat")} nothing={gettext("there is no conversation to show")} />
          <% @impersonation == :unavailable -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <div class="wrap" id="gate-unavailable">
              <.error_state class="gate-unavailable" body={Guard.message()} retry_event="retry_load" />
            </div>
          <% @impersonation == :out_of_scope -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <div class="wrap">
              <div class="card" id="out-of-scope" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="not-in-scope">
                  {gettext("This account is not in your scope.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 0;font-size:13px">
                  {gettext("Your operator assignment does not cover this tenant, so its conversations are not available to you and no impersonation session can be opened for it.")}
                </p>
              </div>
            </div>
          <% @impersonation == :denied -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <div class="wrap">
              <div class="card" id="impersonation-required" style="padding:22px 20px">
                <div style="color:var(--red);font-weight:600" id="no-session">
                  {gettext("Access denied — no active impersonation session for this tenant.")}
                </div>
                <p style="color:var(--muted);margin:10px 0 14px;font-size:13px">
                  <.sentence text={gettext("Reading a specific tenant's conversation is a per-tenant drill-in: it requires a short-TTL, reason-required <b>impersonation session</b>, recorded in the tenant's audit ledger (who / when / why). Start one below — the conversation still renders masked.")} />
                </p>
                <div :if={@open_error} id="open-error" style="color:#B42318;font-size:12px;margin-bottom:8px">
                  {@open_error}
                </div>
                <form phx-submit="open_session" id="open-session-form" style="display:flex;gap:8px;align-items:flex-start">
                  <input
                    type="text"
                    name="reason"
                    id="session-reason-input"
                    placeholder={gettext("Reason (e.g. ticket #1234: dispatch dispute)")}
                    style="flex:1;padding:8px 10px;border:1px solid #D0D5DD;border-radius:8px;font-size:13px"
                  />
                  <button type="submit" id="start-session-btn" style="padding:8px 14px;border-radius:8px;background:#3B4CCA;color:#fff;font-size:13px">
                    {gettext("Start session (masked)")}
                  </button>
                </form>
              </div>
            </div>
          <% @no_thread and @load_error != nil -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <div class="wrap">
              <.error_state class="thread-error" body={@load_error} retry_event="retry_load" />
            </div>
          <% @no_thread -> %>
            <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]} />
            <div class="wrap">
              <div class="card" id="no-thread" style="padding:22px 20px;color:var(--muted)">
                {gettext("Conversation not available.")}
              </div>
            </div>
          <% true -> %>
            <.topbar
              title={@thread.subject || gettext("Conversation")}
              crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat"), @thread.subject || gettext("Conversation")]}
            >
              <:actions>
                <span class="lane">{gettext("%{plane_note} · disclosure: %{disclosure_mode}", plane_note: plane_note(@samen_mount), disclosure_mode: @thread.disclosure_mode)}</span>
                <.button
                  :if={@can_write and @thread.status == :open}
                  id="close-conversation"
                  phx-click="close_conversation"
                  confirm={gettext("Close this conversation? Nobody can write in it until somebody reopens it.")}
                >{gettext("Close")}</.button>
                <.button :if={@can_write and @thread.status == :closed} id="reopen-conversation" phx-click="reopen_conversation">{gettext("Reopen")}</.button>
              </:actions>
            </.topbar>

            <div :if={@session_info} id="session-accountability" class="wrap" style="padding-bottom:0">
              <div class="card" style="padding:10px 14px;font-size:12px;color:var(--muted)">
                <Samen.Web.Operator.SessionLine.session_line info={@session_info} text={gettext("<b>Masked impersonation session.</b> operator <operator/> · reason: <reason/> · expires <expires/> — recorded in this tenant's audit ledger.")} />
              </div>
            </div>

            <div class="wrap chat-layout">
            <div class="chat-main">
              <.error_state :if={:messages in @section_errors} class="messages-error" body={Guard.message()} retry_event="retry_load" />
              <%!-- The outer element is laid out from its end, so the newest message stays in view without a script. --%>
              <div id="chat-scroll" class="chat-scroll" tabindex="0" role="log" aria-label={gettext("Messages")}>
              <div id="chat-messages" class="chat-messages">
                <div :if={@earlier_hidden} id="earlier-messages-hidden" class="chat-earlier" style="text-align:center;color:var(--muted);font-size:12px;padding:8px 0">
                  {gettext("Earlier messages are not shown — this is the latest part of the conversation.")}
                </div>
                <.chat_message
                  :for={%{message: m, cards: cards} <- @messages}
                  message={m}
                  handle={Map.get(@handles, m.participant_id)}
                  cards={cards}
                  mine={m.sender_party == plane_party(@samen_mount)}
                />
              </div>
              </div>

              <p :if={@thread.status == :closed} id="conversation-closed" style="color:var(--muted);font-size:13px;padding:8px 0">{OpenThread.message()}</p>
              <form :if={@thread.status != :closed and (@can_write or @impersonation == :active)} class="chat-composer" phx-submit="send" id="chat-composer">
                <%!-- A new id after each message that was sent: an input that has the focus keeps its text otherwise. --%>
                <input type="text" name="body" id={"chat-body-#{@sent}"} maxlength={longest_message()} phx-mounted={@sent > 0 && Phoenix.LiveView.JS.focus()} aria-label={gettext("Message")} placeholder={gettext("Message… (paste a samen:crm.person:<id> ref to unfurl)")} autocomplete="off" />
                <.button variant="primary" type="submit">{gettext("Send")}</.button>
              </form>
            </div>

            <aside class="chat-aside">
              <div class="gtitle"><h3>{gettext("Participants")}</h3><span class="n">{length(@participants)}</span></div>
              <.error_state :if={:participants in @section_errors} class="participants-error" body={Guard.message()} retry_event="retry_load" />
              <.presence_roster :if={:participants not in @section_errors} participants={@participants} />
              <OperatorFields.more_fields resource={Mount.resource(@samen_mount, ChatThread)} record={@thread} />
            </aside>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers -----------------------------------------------------------------

  defp assign_empty(socket) do
    assign(socket,
      no_thread: true,
      thread: nil,
      participants: [],
      handles: %{},
      messages: [],
      earlier_hidden: false,
      composer: "",
      impersonation: :none,
      session_info: nil,
      open_error: nil,
      load_error: nil,
      section_errors: []
    )
  end

  # T153 gate plumbing (see `Samen.Web.Chat.ThreadsLive` for the identity-resolution note).
  defp operator_plane?(%Mount{plane: %{kind: :operator}}), do: true
  defp operator_plane?(_), do: false

  defp gate_operator_id(socket) do
    present(socket.assigns[:samen_operator_id]) || plane_operator_id(socket.assigns[:samen_mount])
  end

  defp plane_operator_id(%Mount{plane: %{operator_id: id}}), do: id
  defp plane_operator_id(_), do: nil

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp present(_), do: nil

  # Attach per-viewer unfurl cards to each loaded message (first render).
  defp attach_cards(mount, scope, messages) do
    Enum.map(messages, fn m ->
      %{message: m, cards: Chat.resolve_cards(mount, scope, m.refs)}
    end)
  end

  defp append_message(socket, mount, scope, message) do
    # The post SUCCEEDED; only the re-read for display failed. Say so (reload shows it) rather
    # than crash the room on a MatchError.
    case Reads.get_message_result(mount, scope, message.id) do
      {:ok, message} ->
        cards = Chat.resolve_cards(mount, scope, message.refs)
        push_message(socket, %{message: message, cards: cards})

      {:error, _} ->
        put_flash(socket, :error, gettext("Your message was sent, but it couldn't be shown just now. Reload to see it."))
    end
  end

  # Append one message entry to the stream-ish assign (kept simple: prepend/append list).
  # De-duplicated by message id: the sender appends its own post optimistically AND receives its
  # own broadcast, so the same id can arrive twice.
  defp push_message(socket, entry) do
    if Enum.any?(socket.assigns.messages, &(&1.message.id == entry.message.id)) do
      socket
    else
      assign(socket, messages: socket.assigns.messages ++ [entry])
    end
  end

  defp handle_map(participants), do: Map.new(participants, fn p -> {p.id, p.handle} end)

  # The first participant on THIS viewer's plane is treated as "self" for the composer send.
  # (A real host wires the authenticated participant; this is the framework default seam.)
  defp self_participant_id(socket, party) do
    case Enum.find(socket.assigns.participants, fn p -> p.party == party end) do
      %{id: id} -> {:ok, id}
      _ -> :error
    end
  end

  defp longest_message, do: @longest_message

  defp plane_party(%Mount{plane: %{kind: :operator}}), do: :operator
  defp plane_party(_), do: :tenant

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator desk · masked")
  defp plane_note(_), do: gettext("your org in the clear")
end
