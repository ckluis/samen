defmodule Samen.Web.Settings.RevealApprovalsLive do
  @moduledoc """
  The framework tenant REVEAL-APPROVER settings LiveView (PP-13; ADR-002 / ADR-040 §4) —
  mounted at `/settings/reveal-approvals` by `Samen.Web.Router.samen_settings_routes/3`.

  ## What it completes (the request → approve → unmask lifecycle)

  An operator files a reveal REQUEST from the impersonation console
  (`Samen.Reveal.Grants.request/1`, opening a PENDING `pii_reveal` approval); the grant
  engine + the DISTINCT-party rule already exist. What was missing (the PP-13 deferral) was
  the tenant surface where a SECOND party actually approves/denies — so in a real deploy no
  grant was ever minted and every reveal denied. THIS surface closes that: an org APPROVER
  sees the org's PENDING reveal-requests and approves (minting the time-boxed grant through
  the EXISTING `Samen.Reveal.Grants.approve/2`) or denies (`Samen.Reveal.Grants.deny/2`).

  ## NOT `Settings.SecurityLive` (RP-ST-4)

  SecurityLive is pinned READ-ONLY by the RP-ST-4 honesty red-path (it refutes every
  `phx-click`/`phx-submit`). Approve/deny are mutations, so they need their OWN LiveView —
  this one. The reveal-access LEDGER (who unmasked what, after the fact) stays on
  SecurityLive, read-only; the approve/deny DECISION lives here.

  ## Enforcement

  Every decision goes through `Samen.Web.Settings.RevealDecision.decide/5`, for the page events and for the plain POSTs the
  row's forms submit without JavaScript (`Samen.Web.Settings.RevealApprovalsController`): the tenant plane, an active owner
  or admin membership, a request in THIS org's pending queue, and a different PERSON than the one who asked. The page only
  decides what to show; a missing button is never the boundary.

    * **Org scope** — the pending read is org-filtered at `Samen.Approvals.list_pending/3`; a cross-org request never
      appears and cannot be decided.
    * **Approver role** — the buttons show for a tenant `:admin`+ membership (`can_approve?`), resolved from the
      authenticated principal's real `Membership.role`. A `member`/`viewer`, or the operator plane, sees a read-only view.
    * **Distinct party** — a party is the signed-in person, not their per-org user id, so a person who is both the operator
      who asked and an admin of this org is one party. The kernel engine and the DB CHECK compare the same person ids.

  ## MASKING — metadata only, the value is NEVER rendered (the whole point)

  Each row shows the requesting OPERATOR, the RECORD (its id, linked to the org's own record screen when one is mounted,
  `Samen.Web.Settings.RevealTrail.links/4`), the reveal ACTION (resource/action), and the operator's REASON. An approval
  covers all protected fields of that record, and the page says so. It NEVER renders the plaintext VALUE
  being requested — that value is exactly what the approver is deciding whether to unmask;
  showing it would defeat the control. No vault read happens here, and no `vt_*` token is
  ever placed in the DOM (`pending_for_org/2` projects token/id/metadata fields only).
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Settings.Live, only: [record_ref: 1, settings_sidebar: 1, operator_plane?: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Settings.Reads
  alias Samen.Web.Settings.RevealDecision
  alias Samen.Web.Settings.RevealTrail
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @impl true
  def mount(params, session, socket) do
    socket = Samen.Web.Live.assign_mount(socket, session)
    socket = Reads.assign_principal(socket, params, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    user_id = Reads.current_user_id(mount, params, session)

    {:ok,
     socket
     |> assign(return_to: nil, decision_notice: nil, party: Reads.party(mount, params, session))
     |> LoadOnce.mounted(session, {org_id, user_id}, &load(&1, org_id, user_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    user_id = Samen.Web.Settings.Reads.reresolve_user(socket, params, org_id)

    {:noreply,
     socket
     |> assign(return_to: return_path(uri))
     |> status_notice(Samen.Web.Outcome.code(socket, :reveal_approvals, org_id, params))
     |> LoadOnce.params({org_id, user_id}, &load(&1, org_id, user_id))}
  end

  # The outcome of a plain POST rides back as a fixed code; the page words it, and a code nobody has just signed says nothing.
  defp status_notice(socket, nil), do: socket
  defp status_notice(socket, code), do: assign(socket, decision_notice: RevealDecision.message(code))

  @doc false
  def load(socket, org_id, user_id) do
    mount = socket.assigns.samen_mount

    socket =
      assign(socket,
        org_id: org_id,
        user_id: user_id,
        pending: [],
        record_paths: %{},
        unrecovered: 0,
        pending_failed: false,
        role_failed: false,
        can_approve?: false,
        approver_role: nil
      )

    if is_nil(org_id) do
      assign(socket, acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    else
      # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`). A denial or a failed lookup is
      # a STATE of the page: the queue is not read and nothing can be decided.
      case TenantActor.assign_actor(socket, org_id) do
        {:ok, socket} -> load_queue(socket, mount, org_id, user_id)
        {:refused, socket} -> socket
      end
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _, user_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns.user_id)

  # The refused state an OPEN page falls into when the guard stops an event: nothing the page loaded is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket),
    do: assign(socket, pending: [], record_paths: %{}, unrecovered: 0, pending_failed: false, role_failed: false, can_approve?: false, approver_role: nil, decision_notice: nil)

  defp load_queue(socket, mount, org_id, user_id) do
    {role, role_failed} = approver_role(mount, socket.assigns.acting_scope, org_id, user_id)

    # A FAILED pending read is the error state (retry), never "No pending reveal requests".
    {pending, unrecovered, pending_failed} =
      case RevealDecision.pending(mount, org_id) do
        {:ok, {rows, n}} -> {rows, n, false}
        {:error, _} -> {[], 0, true}
      end

    assign(socket,
      pending: pending,
      record_paths: RevealTrail.links(mount, socket.assigns.acting_scope, org_id, Enum.map(pending, & &1.subject_id)),
      unrecovered: unrecovered,
      pending_failed: pending_failed,
      role_failed: role_failed,
      approver_role: role,
      can_approve?: can_approve?(mount, role)
    )
  end

  @impl true
  TenantActor.refuse_events(["approve", "deny"])

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.user_id)}

  def handle_event("approve", %{"request" => request_id}, socket) do
    decide(socket, request_id, :approve)
  end

  def handle_event("deny", %{"request" => request_id}, socket) do
    decide(socket, request_id, :deny)
  end

  # The decision itself is `RevealDecision.decide/5`, which resolves plane, role, queue and person again. The page words the
  # outcome, and reloads the queue when the record moved on (decided now, or decided already by somebody else).
  defp decide(socket, request_id, action) do
    %{samen_mount: mount, org_id: org_id, user_id: user_id} = socket.assigns

    case RevealDecision.decide(mount, org_id, party(socket), request_id, action) do
      {:ok, _decided} ->
        outcome = if action == :approve, do: :approved, else: :denied
        {:noreply, socket |> notice(outcome) |> load(org_id, user_id)}

      {:error, :already_decided} ->
        {:noreply, socket |> notice(:already_decided) |> load(org_id, user_id)}

      {:error, refusal} ->
        {:noreply, notice(socket, refusal)}
    end
  end

  # Who decides: the session's person, derived at `mount/3`. A disarmed dev page that nobody signed in to acts as the user
  # it was opened for (`RevealDecision` refuses that leg on an armed host).
  defp party(%{assigns: %{party: %{ref: ref} = party}}) when ref != :none, do: party

  defp party(%{assigns: %{user_id: user_id}}) when is_binary(user_id), do: %{ref: {:dev, user_id}, session_ids: []}
  defp party(_socket), do: %{ref: :none, session_ids: []}

  defp notice(socket, outcome), do: assign(socket, decision_notice: RevealDecision.message(outcome))

  # The approver's REAL tenant role, resolved from the authenticated principal's Membership
  # (the InvitationsLive precedent). Fail-closed: no membership → nil → not an approver. Returns
  # `{role, failed?}`: a FAILED lookup is still fail-closed (no approve buttons) but the screen
  # says "couldn't check your role" instead of claiming the role is too low.
  defp approver_role(mount, scope, org_id, user_id) when is_binary(org_id) and is_binary(user_id) do
    case Reads.current_membership_result(mount, scope, user_id, org_id) do
      {:ok, %{role: role}} -> {role, false}
      {:error, :unavailable} -> {nil, true}
      _ -> {nil, false}
    end
  end

  defp approver_role(_mount, _scope, _org_id, _user_id), do: {nil, false}

  # Tenant plane + `:admin`+ rank. The operator (impersonation) plane is read-only, so an
  # operator can never approve their own requests here (they would also be blocked as
  # non-distinct, but the plane gate refuses first).
  defp can_approve?(mount, role) do
    not operator_plane?(mount) and Samen.Scope.Role.at_least?(role, :admin)
  end

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns = assign_new(assigns, :decision_notice, fn -> nil end)

    ~H"""
    <div id="settings-reveal-approvals">
      <.app_shell>
        <:sidebar>
          <.settings_sidebar mount={@samen_mount} org_id={@org_id} user_id={@user_id} active={:reveal_approvals} />
        </:sidebar>

        <.topbar title={gettext("Reveal approvals")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Settings"), gettext("Reveal approvals")]}>
          <:actions></:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% is_nil(@org_id) -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Reveal approvals")} nothing={gettext("there are no reveal requests to show")} />
        <% true -> %>
          <div class="wrap">
            <div id="reveal-approvals-panel">
              <div class="gtitle">
                <h3>{gettext("Pending reveal requests")}</h3>
                <span class="lane">
                  {gettext("an operator has asked to see a record's protected fields. Approving shows that operator %{coverage}. You see who asked, which record and why, never a field's value.", coverage: RevealTrail.coverage())}
                </span>
              </div>

              <p :if={@decision_notice} id="reveal-approval-notice" style="color:#26307a">{@decision_notice}</p>

              <p :if={operator_plane?(@samen_mount)} id="reveal-approvals-operator-note" style="color:var(--muted)">
                {gettext("Approving and denying are tenant-plane actions.")}
              </p>

              <.error_state :if={@role_failed} class="role-error" body={Guard.message()} retry_event="retry_load" />

              <p
                :if={not operator_plane?(@samen_mount) and not @can_approve? and not @role_failed}
                id="reveal-approvals-role-note"
                style="color:var(--muted)"
              >
                {gettext("Deciding a reveal request requires an admin role — this is a read-only view for your role.")}
              </p>

              <table id="reveal-approvals-table" class="tbl">
                <thead>
                  <tr>
                    <th scope="col">{gettext("Operator")}</th>
                    <th scope="col">{gettext("Record")}</th>
                    <th scope="col">{gettext("Reveal action")}</th>
                    <th scope="col">{gettext("Reason")}</th>
                    <th scope="col">{gettext("Requested")}</th>
                    <th scope="col"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={p <- @pending} class="reveal-approval-row" id={"reveal-approval-#{p.request_id}"}>
                    <td class="ra-operator">{p.requestor_id}</td>
                    <td class="ra-subject mono" style="font-size:12px"><.record_ref id={p.subject_id} path={@record_paths[p.subject_id]} /></td>
                    <td class="ra-field" style="font-size:12px">{field_label(p.resource, p.action)}</td>
                    <td class="ra-reason" style="font-size:12px">{p.reason}</td>
                    <td class="ra-requested">{fmt(p.requested_at)}</td>
                    <td>
                      <%= if @can_approve? do %>
                        <.decision_form mount={@samen_mount} org_id={@org_id} request_id={p.request_id} action="approve" label={gettext("Approve")} />
                        <.decision_form mount={@samen_mount} org_id={@org_id} request_id={p.request_id} action="deny" label={gettext("Deny")} />
                      <% end %>
                    </td>
                  </tr>
                  <tr :if={@pending_failed} id="reveal-approvals-unavailable">
                    <td colspan="6">
                      <.error_state class="pending-error" body={Guard.message()} retry_event="retry_load" />
                    </td>
                  </tr>
                  <tr :if={@unrecovered > 0} id="reveal-approvals-partial">
                    <td colspan="6" style="color:var(--muted)">
                      {gettext("%{unrecovered} pending reveal request(s) could not be shown. This list is incomplete; reload to retry.", unrecovered: @unrecovered)}
                    </td>
                  </tr>
                  <tr :if={@pending == [] and @unrecovered == 0 and not @pending_failed}>
                    <td colspan="6" id="reveal-approvals-empty" style="color:var(--muted)">
                      {gettext("No pending reveal requests for this org.")}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # A real `method="post"` form (it works with no script); with script the same submit is the page event.
  attr(:mount, :any, required: true)
  attr(:org_id, :string, required: true)
  attr(:request_id, :string, required: true)
  attr(:action, :string, required: true)
  attr(:label, :string, required: true)

  defp decision_form(assigns) do
    assigns =
      assign(assigns, :to, "#{Mount.label(assigns.mount, :settings_path, "/settings")}/reveal-approvals/#{assigns.request_id}/#{assigns.action}")

    ~H"""
    <form id={"#{@action}-form-#{@request_id}"} method="post" action={@to} phx-submit={@action} style="display:inline">
      <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token_for(@to)} />
      <input type="hidden" name="org" value={@org_id} />
      <input type="hidden" name="request" value={@request_id} />
      <button type="submit" class="btn" id={"#{@action}-btn-#{@request_id}"}>{@label}</button>
    </form>
    """
  end

  # The requested reveal ACTION, human-legible: strip the "Elixir." module prefix from `resource`
  # and pair it with the `action`. Both are token/metadata (a module + action name) — never
  # a vault value.
  defp field_label(resource, action) do
    res = resource |> to_string() |> String.replace_prefix("Elixir.", "")
    [res, action] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  defp fmt(%DateTime{} = at), do: Samen.Format.datetime(at)
  defp fmt(_), do: "—"
end
