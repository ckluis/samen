defmodule Samen.Web.Chat.ThreadsLive do
  @moduledoc false
  # Framework Chat / inbox (ADR-012 §6.1) — lists the mount's chat threads for the current org,
  # on the mount's plane. A tenant mount lists the org's own threads (clear); an operator-desk
  # mount (impersonation over a tenant org) lists the SAME tenant-owned threads (cross-plane).
  #
  # No PII on the thread header (subject/kind/status), so the list itself is plane-neutral; the
  # masking lives in the room (`Samen.Web.Chat.ThreadLive`) where bodies + identities render.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.CRM.Live, only: [assign_mount: 2]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, switcher: 1, return_path: 1]

  alias Samen.Web.Chat
  alias Samen.Web.Chat.Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.Operator.Impersonation
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket =
      socket
      |> assign_mount(session)
      |> maybe_assign_operator_identity(session, params)

    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    # The session's principal, org-less: a new conversation's initiator is derived from it per org.
    ref = Samen.Web.Settings.Reads.principal_ref(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id, flash_note: nil, principal_ref: ref) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  # T153 — on the OPERATOR desk-chat plane, resolve the acting operator identity the
  # impersonation-session gate keys on (same seam the other per-tenant drill-ins use). The
  # TENANT plane never gates → left untouched (no new assigns, byte-for-byte the old mount).
  defp maybe_assign_operator_identity(socket, session, params) do
    if operator_plane?(socket.assigns[:samen_mount]) do
      Impersonation.assign_identity(socket, session, params)
    else
      socket
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.requested_org(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> ensure_flash()
    |> ensure_return_to()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, threads: [], expose_identity: false, section_errors: [])
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    # No tenant resolved → nothing to gate; render the no-org card, never the denied panel.
    |> assign(impersonation: :none, session_info: nil, open_error: nil)
  end

  def load(socket, org_id) do
    mount = socket.assigns.samen_mount

    socket =
      socket
      |> assign_new(:acting_scope, fn -> nil end)
      |> assign_new(:actor_state, fn -> :ok end)
      |> assign_new(:can_write, fn -> false end)
      |> assign_new(:can_admin, fn -> false end)
      |> assign_new(:typed, fn -> %{} end)
      |> assign_new(:refused, fn -> nil end)

    # T153 — the desk-chat inbox lists ONE resolved tenant's threads. On the OPERATOR plane that
    # is a per-tenant drill-in (peering into one tenant's conversation list) → it now requires a
    # real, audited `Samen.Impersonation` session for THIS org (deny-on-read), same accountability
    # gate the deliverability/automation/activity drill-ins carry (T150). Tenant plane: not gated.
    case gate(socket, mount, org_id) do
      :out_of_scope ->
        socket
        |> ensure_flash()
        |> ensure_return_to()
        |> assign(no_org: false, org_id: org_id, threads: [], expose_identity: false, section_errors: [])
        |> assign(impersonation: :out_of_scope, session_info: nil, open_error: nil)

      :denied ->
        socket
        |> ensure_flash()
        |> ensure_return_to()
        |> assign(no_org: false, org_id: org_id, threads: [], expose_identity: false, section_errors: [])
        |> assign(impersonation: :denied, session_info: nil, open_error: nil)

      :unavailable ->
        socket
        |> ensure_flash()
        |> ensure_return_to()
        |> assign(no_org: false, org_id: org_id, threads: [], expose_identity: false, section_errors: [])
        |> assign(impersonation: :unavailable, session_info: nil, open_error: nil)

      {:ok, session_info} ->
        case acting(socket, mount, org_id) do
          {:ok, socket, scope} -> load_for(socket, mount, org_id, scope, session_info)
          {:refused, socket} -> load_refused(socket, org_id)
        end
    end
  end

  # WHO acts. On the TENANT plane: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`; a denial or a failed lookup is a STATE of the page and nothing is read. The
  # OPERATOR desk plane has no membership: its reads run as the plane's own scope behind the impersonation gate above, and
  # it offers no write control (`can_write` / `can_admin` false).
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

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> ensure_flash()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, threads: [], expose_identity: false, section_errors: [])
    |> assign(impersonation: ok_state(socket.assigns.samen_mount), session_info: nil, open_error: nil)
  end

  defp load_for(socket, mount, org_id, scope, session_info) do
    # Each read fails on its own (`section_errors`): a failed inbox read is not "No
    # conversations yet." (whose CTA invites duplicate starts), and a failed disclosure read
    # is not "masked" — the setting card says it could not be loaded.
    threads = Reads.threads_result(mount, scope)
    setting = Reads.disclosure_setting_result(mount, scope)

    socket
    |> ensure_flash()
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      threads: Guard.value(threads, []),
      expose_identity: match?({:ok, %{expose_identity_to_support: true}}, setting),
      section_errors:
        for({key, result} <- [threads: threads, disclosure: setting], Guard.unavailable?(result), do: key)
    )
    |> assign(impersonation: ok_state(mount), session_info: session_info, open_error: nil)
  end

  # The gate for the shared chat LiveView: TENANT plane is never gated (`{:ok, nil}` → render as
  # before); OPERATOR plane consults `Samen.Web.Operator.Impersonation.gate/2` keyed on the
  # RESOLVED tenant org (deny-on-read). Only the `{:ok, _} | :denied` distinction is used here —
  # the chat scope/masking is built from the mount, not the gate actor.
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

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # `load/2` is called both from `mount/3` (flash already nil) and directly from the render
  # test harness (which never runs `mount/3`); default the flash so `render/1` is total.
  defp ensure_flash(socket) do
    if Map.has_key?(socket.assigns, :flash_note),
      do: socket,
      else: assign(socket, flash_note: nil)
  end

  # ---------------------------------------------------------------------------
  # The 3-state identity model, WRITE side (§5) — inherited by every host's inbox.
  # These events run only on the TENANT plane (the operator desk gets a read-only inbox;
  # a masked operator can neither flip an org's setting nor open a tenant conversation).
  # ---------------------------------------------------------------------------

  # State 3 — the tenant-wide setting: admin toggles org-wide identity disclosure to support.
  # The kit error state's "Try again" (a failed inbox / disclosure read).
  @impl true
  TenantActor.refuse_events(["toggle_disclosure", "new_conversation"])

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  # The org-wide disclosure flip is an ADMIN's: the handler checks the person's own role (the kernel's `RoleAtLeast :admin`
  # on the setting is the second line), and the write runs as that person.
  def handle_event("toggle_disclosure", params, socket) do
    cond do
      not tenant_plane?(socket) ->
        {:noreply, socket}

      not TenantActor.admin?(socket) ->
        {:noreply, assign(socket, flash_note: disclosure_error_note(%Ash.Error.Forbidden{}))}

      true ->
        expose? = params["expose_identity"] in [true, "true", "on"]
        mount = socket.assigns.samen_mount

        toggle_disclosure(socket, mount, expose?)
    end
  end

  # State 2 — start a conversation with the per-conversation initiator opt-in.
  def handle_event("new_conversation", %{"subject" => subject} = params, socket)
      when is_binary(subject) and subject != "" do
    if tenant_plane?(socket) and TenantActor.member?(socket) do
      start_conversation(socket, params, subject)
    else
      {:noreply, socket}
    end
  end

  def handle_event("new_conversation", _params, socket), do: {:noreply, socket}

  # T153 — the open-session-with-reason affordance the OPERATOR denied state renders. Opens a
  # REAL `Samen.Impersonation` session (reason required, same-tx audit + auto-expire, tenant-
  # visible ledger) for the acting operator over this tenant org, then re-renders the inbox.
  def handle_event("open_session", %{"reason" => reason}, socket) do
    org_id = socket.assigns[:org_id]
    operator_id = gate_operator_id(socket)

    # R-B: a scoped-out operator can never mint a session (§16.4a) — refuse before open. Inert
    # when no product scope is configured.
    if Impersonation.scope_ok?(socket, operator_id, org_id) do
      case Impersonation.open(operator_id, socket.assigns[:samen_operator_role], org_id, reason) do
        {:ok, _session} -> {:noreply, load(socket, org_id)}
        {:error, why} -> {:noreply, assign(socket, open_error: open_error_copy(why))}
      end
    else
      {:noreply, load(socket, org_id)}
    end
  end

  defp toggle_disclosure(socket, mount, expose?) do
    case Chat.set_disclosure_setting_as(mount, socket.assigns.acting_scope, expose?) do
      {:ok, _setting} ->
        {:noreply,
         socket
         |> assign(expose_identity: expose?)
         |> assign(flash_note: disclosure_note(expose?))}

      {:error, error} ->
        {:noreply, assign(socket, flash_note: disclosure_error_note(error))}
    end
  end

  defp start_conversation(socket, params, subject) do
    mount = socket.assigns.samen_mount
    share? = params["share_identity"] in [true, "true", "on"]

    case Chat.start_conversation(mount, socket.assigns.acting_scope, %{
           org_id: socket.assigns.org_id,
           subject: subject,
           handle: default_handle(params),
           full_name: default_full_name(params),
           principal_id: initiator_user_id(socket),
           share_identity: share?,
           more_fields: OperatorFields.attrs(Mount.resource(mount, ChatThread), more(params))
         }) do
      {:ok, _thread} ->
        {:noreply,
         socket
         |> load(socket.assigns.org_id)
         |> assign(flash_note: new_conversation_note(share?), typed: %{}, refused: nil)}

      {:error, error} ->
        note = if OperatorFields.errors(Mount.resource(mount, ChatThread), error) == [], do: gettext("try again"), else: gettext("a field of the form has to be put right first")
        {:noreply, assign(socket, flash_note: gettext("Could not start conversation. Nothing was created — %{note}.", note: note), typed: params, refused: error)}
    end
  end

  defp more(%{"more" => %{} = more}), do: more
  defp more(_params), do: %{}

  # The initiator's per-org `Identity.User` id (what an @-mention is addressed to), derived from the
  # session principal `mount/3` resolved through `Samen.Auth.OrgActor`; nil when no user resolves.
  defp initiator_user_id(%{assigns: %{acting_scope: %Samen.Scope{actor: %{resolved: true, id: id}}}}), do: id

  defp initiator_user_id(socket) do
    case Samen.Web.Settings.Reads.actor_in_org(
           socket.assigns[:samen_mount],
           socket.assigns[:org_id],
           socket.assigns[:principal_ref] || :none
         ) do
      {:ok, %{id: id}} -> id
      _ -> nil
    end
  end

  # A denial is "admin only"; anything else is a failed write — say so, never claim a denial.
  defp disclosure_error_note(%Ash.Error.Forbidden{}), do: gettext("Not permitted — admin only.")
  defp disclosure_error_note(_), do: gettext("Could not save that setting. Nothing was changed — try again.")

  defp open_error_copy(:reason_required), do: gettext("A reason for access is required.")
  defp open_error_copy(:not_authorized), do: gettext("Your operator role may not open an impersonation session.")
  defp open_error_copy({:pii_shaped_reason, _}), do: gettext("The reason must name the ticket, not the person.")
  defp open_error_copy(_), do: gettext("The impersonation session could not be opened.")

  @impl true
  def render(assigns) do
    ~H"""
    <div id="chat-threads">
      <.app_shell>
        <:sidebar>
          <div class="side-min">
            <b>{CurrentOrg.name(@samen_mount, @org_id)}</b>
            <span>{gettext("Chat")}</span>
            <.switcher :if={tenant_plane?(assigns)} mount={@samen_mount} org_id={@org_id} return_to={@return_to} compact />
            <.account_footer mount={@samen_mount} org_id={@org_id} initials="C" />
          </div>
        </:sidebar>

        <.topbar title={gettext("Chat")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Chat")]}>
          <:actions>
            <span class="lane">{plane_note(@samen_mount)}</span>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
          <% @actor_state in [:denied, :unavailable, :below_role] -> %>
            <.actor_refused state={@actor_state} title={gettext("Chat")} nothing={gettext("there are no conversations to show")} />
          <% @impersonation == :unavailable -> %>
            <div class="wrap" id="gate-unavailable">
              <.error_state class="gate-unavailable" body={Guard.message()} retry_event="retry_load" />
            </div>
          <% @impersonation == :out_of_scope -> %>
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
          <div class="wrap">
            <div class="card" id="impersonation-required" style="padding:22px 20px">
              <div style="color:var(--red);font-weight:600" id="no-session">
                {gettext("Access denied — no active impersonation session for this tenant.")}
              </div>
              <p style="color:var(--muted);margin:10px 0 14px;font-size:13px">
                <.sentence text={gettext("Reading a specific tenant's chat is a per-tenant drill-in: it requires a short-TTL, reason-required <b>impersonation session</b>, recorded in the tenant's audit ledger (who / when / why). Start one below — the conversation still renders masked.")} />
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
          <% true -> %>
          <%= if @no_org do %>
            <.no_org_card mount={@samen_mount} />
          <% else %>
          <div class="wrap">
            <div :if={@flash_note} id="chat-flash" class="chat-flash">{@flash_note}</div>

            <div :if={@session_info} id="session-accountability" class="card" style="padding:10px 14px;margin-bottom:12px;font-size:12px;color:var(--muted)">
              <Samen.Web.Operator.SessionLine.session_line info={@session_info} text={gettext("<b>Masked impersonation session.</b> operator <operator/> · reason: <reason/> · expires <expires/> — recorded in this tenant's audit ledger.")} />
            </div>

            <%= if tenant_plane?(assigns) do %>
              <div class="card chat-settings" id="chat-identity-setting" style="margin-bottom:16px">
                <div class="gtitle" style="margin-top:0">
                  <h3>{gettext("Identity disclosure to support")}</h3>
                  <.pill :if={:disclosure not in @section_errors} variant={if @expose_identity, do: "info", else: "mut"}>
                    {if @expose_identity, do: gettext("org-wide"), else: gettext("masked")}
                  </.pill>
                </div>
                <.error_state :if={:disclosure in @section_errors} class="disclosure-error" body={Guard.message()} retry_event="retry_load" />
                <p style="color:var(--muted);margin:6px 0 12px">
                  <.sentence text={gettext("When ON, SaaS support sees the REAL identity of your team's chat participants (state 3, tenant-wide). When OFF, participants stay <code>••••</code> unless the person who starts a conversation opts to share their own name (state 2).")} />
                </p>
                <form :if={:disclosure not in @section_errors and @can_admin} phx-change="toggle_disclosure" id="disclosure-form">
                  <label class="chat-switch">
                    <input
                      type="checkbox"
                      name="expose_identity"
                      checked={@expose_identity}
                      id="expose-identity-toggle"
                    />
                    <span>{gettext("Expose participant identity to SaaS support (tenant-wide)")}</span>
                  </label>
                </form>
              </div>

              <div :if={@can_write} class="card chat-new" id="chat-new-conversation" style="margin-bottom:16px">
                <div class="gtitle" style="margin-top:0"><h3>{gettext("New conversation")}</h3></div>
                <form phx-submit="new_conversation" id="new-conversation-form">
                  <input type="text" name="subject" placeholder={gettext("Subject…")} value={@typed["subject"]} autocomplete="off" required />
                  <input type="text" name="handle" placeholder={gettext("Your handle (e.g. dispatch)")} value={@typed["handle"]} autocomplete="off" />
                  <OperatorFields.inputs
                    resource={Mount.resource(@samen_mount, ChatThread)}
                    form={OperatorFields.form(Mount.resource(@samen_mount, ChatThread), nil, more(@typed), as: "more", id: "new-conversation-more", error: @refused)}
                  />
                  <label class="chat-switch" style="margin:10px 0">
                    <input type="checkbox" name="share_identity" id="share-identity-optin" />
                    <span>{gettext("Share MY identity with support for this conversation (initiator opt-in)")}</span>
                  </label>
                  <.button variant="primary" type="submit">{gettext("Start conversation")}</.button>
                </form>
              </div>
            <% end %>

            <div id="threads">
              <div class="gtitle">
                <h3>{gettext("Conversations")}</h3>
                <span class="n">{length(@threads)}</span>
              </div>
              <.error_state :if={:threads in @section_errors} class="threads-error" body={Guard.message()} retry_event="retry_load" />
              <.empty_state
                :if={@threads == [] and :threads not in @section_errors}
                class="threads-empty"
                icon="❝"
                title={gettext("No conversations yet.")}
                body={gettext("Start a conversation above — it shows up here for both sides of the thread.")}
              />
              <.data_table :if={@threads != []}>
                <:head>
                  <th style="width:50%">{gettext("Subject")}</th>
                  <th style="width:20%">{gettext("Kind")}</th>
                  <th style="width:15%">{gettext("Status")}</th>
                  <th style="width:15%">{gettext("Disclosure")}</th>
                </:head>
                <tr :for={t <- @threads} class="thread-row" id={"thread-#{t.id}"}>
                  <td>
                    <a href={thread_path(@samen_mount, @org_id, t.id)} style="color:#3B4CCA;text-decoration:none">
                      {t.subject || gettext("Conversation")}
                    </a>
                  </td>
                  <td style="color:var(--muted)">{Samen.UI.Names.name(t.kind)}</td>
                  <td><.pill variant={status_variant(t.status)}>{Samen.UI.Names.name(t.status)}</.pill></td>
                  <td style="color:var(--muted)">{Samen.UI.Names.name(t.disclosure_mode)}</td>
                </tr>
              </.data_table>
              <.list_cut shown={@threads} />
            </div>
          </div>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp thread_path(mount, org_id, id),
    do: "#{Mount.label(mount, :chat_path, "/chat")}/#{id}?org=#{org_id}"

  defp status_variant(:open), do: "ok"
  defp status_variant(_), do: "mut"

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator desk · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  # The write-side identity controls are TENANT-plane only: a masked operator can neither flip
  # an org's disclosure setting nor open a tenant conversation on the tenant's behalf. Accepts
  # either a `%Socket{}` (from `handle_event`) or an `assigns` map (from `render/1`).
  defp tenant_plane?(%Phoenix.LiveView.Socket{assigns: assigns}), do: tenant_plane?(assigns)
  defp tenant_plane?(%{samen_mount: %Mount{plane: %{kind: :operator}}}), do: false
  defp tenant_plane?(%{samen_mount: %Mount{}}), do: true
  defp tenant_plane?(_), do: false

  # T153 gate plumbing. `operator_plane?/1` inspects the MOUNT (not assigns), so it is total
  # for `load/2` (which only carries `:samen_mount`). The acting operator id keying the gate is
  # the authenticated operator principal (`:samen_operator_id`, production) OR — for the desk
  # mount whose plane BAKES the acting operator id at config time — the plane's `operator_id`.
  defp operator_plane?(%Mount{plane: %{kind: :operator}}), do: true
  defp operator_plane?(_), do: false

  defp gate_operator_id(socket) do
    present(socket.assigns[:samen_operator_id]) || plane_operator_id(socket.assigns[:samen_mount])
  end

  defp plane_operator_id(%Mount{plane: %{operator_id: id}}), do: id
  defp plane_operator_id(_), do: nil

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp present(_), do: nil

  defp default_handle(%{"handle" => h}) when is_binary(h) and h != "", do: h
  defp default_handle(_), do: "tenant"

  defp default_full_name(%{"first" => f, "last" => l}) when is_binary(f) and is_binary(l),
    do: %Samen.Type.FullName{first: f, last: l}

  defp default_full_name(_), do: nil

  defp disclosure_note(true),
    do: gettext("Identity disclosure ON — support sees participant identities on NEW conversations.")

  defp disclosure_note(false),
    do: gettext("Identity disclosure OFF — participants are masked to support (masked floor).")

  defp new_conversation_note(true),
    do: gettext("Conversation started — you shared YOUR identity with support (initiator opt-in).")

  defp new_conversation_note(false),
    do: gettext("Conversation started — your identity stays masked to support.")
end
