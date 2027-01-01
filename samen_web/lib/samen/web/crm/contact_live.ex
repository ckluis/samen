defmodule Samen.Web.CRM.ContactLive do
  @moduledoc """
  Framework CRM / Contact detail (`/crm/contacts/:id`) — 🔒 PII surface (ADR-011 §4.1).

  A tabbed detail page (Overview · Activity · Deals) over the host's `<ns>.Person`, read via
  `Samen.Web.CRM.Reads.get_contact/3`. `full_name`/`emails`/`phones` are vault-routed PII
  resolved through `Samen.Api.PiiResolution`:

    * TENANT plane — the org reads its OWN contact in CLEAR (view + email its own people).
    * OPERATOR / impersonation plane — the SAME fields render `%Masked{}` (→ ••••), and the
      log-activity composer is HIDDEN (an operator does not author into a tenant's timeline).

  ## MASKING INVARIANT

  This LiveView NEVER calls `Samen.Vault.reveal/3`, NEVER unwraps a `%Masked{}`, and has NO
  "show plaintext" branch. It renders whatever the resolver returned — a `%Masked{}` renders
  `••••` via `Phoenix.HTML.Safe`. The masking helpers are copied in posture from
  `Samen.Web.CRM.ContactsLive` (render `%Masked{}` as-is; only reshape a plaintext string).

  ## A3 write side — edit + delete + the kit-form composer (AC-G1-1/2, MC-1/MC-2)

  "Edit contact" opens a `modal/1` hosting an `AshPhoenix.Form.for_update/3` over the
  PLANE-RESOLVED record — so on the operator plane the vaulted `full_name` arrives as
  `%Masked{}` and `full_name_field/1`/`form_field/1` render the read-only `••••`
  placeholder with NO `name` attribute (nothing can submit). On the tenant plane the
  name edits through nested first/last inputs that the composite `Samen.Type.FullName`
  casts, and the write routes through the vault write path (MC-2). An operator-plane
  plaintext write is REJECTED at the Ash write path by `Samen.Pii.WriteGuard` (MC-1) —
  the modal's plane gating is UX, not the enforcement. The log-activity composer is the
  A2 kit form now (`simple_form`/`form_field`, inline errors) — same tenant-plane-only
  posture as before. Delete carries the `delete_confirm/1` interlock and navigates back
  to the contacts list.

  "More fields" on the Overview tab shows the fields the operator of the app added (`Samen.Web.OperatorFields`), and the edit form has an
  input for each one the organisation's people may write. A vaulted one is masked like the name.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI

  import Samen.Web.CRM.Live,
    only: [
      assign_mount: 2,
      crm_sidebar: 1,
      full_name_field: 1,
      mail_timeline_entries: 1,
      merge_timeline: 2
    ]

  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.ObjectRef.FieldValue, only: [opaque: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.ObjectRef.FieldValue

  alias Samen.Web.CRM.Reads
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Automation.StartOn
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    contact_id = Map.get(params, "id")

    {:ok,
     socket
     |> assign(org_id: org_id, contact_id: contact_id, active_tab: "overview", return_to: nil)
     |> LoadOnce.mounted(session, {org_id, contact_id}, &load(&1, org_id, contact_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    contact_id = Map.get(params, "id") || socket.assigns.contact_id
    tab = Map.get(params, "tab") || "overview"

    {:noreply,
     socket
     |> assign(org_id: org_id, contact_id: contact_id, active_tab: tab, return_to: return_path(uri))
     |> LoadOnce.params({org_id, contact_id}, &load(&1, org_id, contact_id))}
  end

  @impl true
  def handle_event("retry_load", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns.contact_id)}
  end

  # Every other event is refused while nobody is acting (a denial or a failed membership lookup): nothing is
  # written with a scope from before the refusal.
  TenantActor.refuse_events()

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: tab)}
  end

  # Log-activity composer (ADR-011 §6.3), now the A2 kit form (AshPhoenix.Form-backed —
  # AC-G1-2 inline errors). Tenant plane only in the UI; the write goes through Ash so
  # OrgScope + the RoleAtLeast(:member) gate + SameOrgFk all apply — this LV adds NO
  # policy. `person_id`/`org_id`/`status`/`completed_at` are server-side facts merged
  # here, never client input.
  def handle_event(event, _params, %{assigns: %{activity_form: nil}} = socket) when event in ["validate_activity", "log_activity"],
    do: {:noreply, put_flash(socket, :error, gettext("Logging activity needs the Work scope, which this app does not mount."))}

  def handle_event("validate_activity", %{"activity" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.activity_form, params)
    {:noreply, assign(socket, activity_form: form)}
  end

  def handle_event("log_activity", %{"activity" => params}, socket) do
    %{samen_mount: mount, org_id: org_id, contact_id: contact_id, acting_scope: scope} = socket.assigns

    # ADR-041 §6.1: the composer now writes a canonical Work Task anchored to this
    # (same-org, OrgScope-loaded) contact via the generic `(subject_key, subject_id)`
    # object-ref — NOT a CRM FK. Server-side facts, never client input. (custom.crm_refs
    # is a migration-only preservation bag; a new single-anchor task needs only the
    # primary anchor, and the Tier-1 custom bag rejects unregistered keys on an Ash write.)
    params =
      Map.merge(params, %{
        "status" => "completed",
        "completed_at" => DateTime.utc_now() |> DateTime.truncate(:second),
        "subject_key" => "crm.person",
        "subject_id" => contact_id,
        "org_id" => org_id
      })

    case Guard.submit_form(:crm_save_contact_activity, socket.assigns[:org_id], socket.assigns.activity_form, params) do
      {:ok, _task} ->
        # The write succeeded; if re-reading the timeline fails, say so (and keep the entries
        # already on screen) rather than rendering the new activity as lost.
        {activities, errors} =
          section(
            Reads.activities_for_person_result(mount, scope, contact_id),
            socket.assigns.activities,
            :activity
          )

        {:noreply,
         assign(socket,
           activity_form: activity_form(mount, scope),
           activities: activities,
           section_errors: Enum.uniq(Enum.reject(socket.assigns.section_errors, &(&1 == :activity)) ++ errors)
         )}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that activity")))}

      {:error, form} ->
        {:noreply, assign(socket, activity_form: form)}
    end
  end

  # -- A3 edit/delete (the write side of the PII detail surface) ---------------

  # A contact that was not found has nothing to edit (the page rendered "not found"): a crafted event for it is a no-op,
  # never a form built over `nil`.
  def handle_event(event, _params, %{assigns: %{contact: nil}} = socket) when event in ["edit_contact", "validate_edit", "save_edit"],
    do: {:noreply, socket}

  def handle_event("edit_contact", _params, socket) do
    %{contact: contact, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_edit: true, edit_form: edit_form(contact, scope))}
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, show_edit: false)}
  end

  def handle_event("validate_edit", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.edit_form, operator_params(socket, params))
    {:noreply, assign(socket, edit_form: form)}
  end

  # The edit submit. On the operator plane the masked `full_name` has NO input (the
  # form_field masked branch), so it never appears in `params`; a hand-crafted plaintext
  # write is REJECTED at the Ash write path by `Samen.Pii.WriteGuard` (MC-1) and renders
  # as a form error — the DB is unchanged. Tenant writes route through the vault (MC-2).
  def handle_event("save_edit", %{"form" => params}, socket) do
    case Guard.submit_form(:crm_edit_contact, socket.assigns[:org_id], socket.assigns.edit_form, operator_params(socket, params)) do
      {:ok, _person} ->
        socket = assign(socket, show_edit: false)
        {:noreply, load(socket, socket.assigns.org_id, socket.assigns.contact_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that contact")))}

      {:error, form} ->
        {:noreply, assign(socket, edit_form: form)}
    end
  end

  # ADR-040 §5.9/T37c: `Person` is `archivable true`, so `Reads.delete_contact/3`'s
  # `Ash.destroy/2` now rides the default SOFT destroy (T36) — this sets
  # `archived_at` rather than removing the row (INV-1: the archived row still
  # masks its vault fields per plane, unchanged by this handler). No cascade is
  # declared for CRM (§5.4), so linked attachments are untouched and the destroy
  # is never refused on their account; any `{:error, _}` here is a genuine
  # failure (e.g. an authorization denial), not the old FK-refusal case.
  def handle_event("delete_contact", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Reads.delete_contact(mount, scope, id) do
      :ok ->
        {:noreply, push_navigate(socket, to: contacts_path(mount, org_id))}

      {:error, _reason} ->
        {:noreply, assign(socket, delete_error: gettext("Could not delete this contact."))}
    end
  end

  @doc false
  def load(socket, nil, _contact_id) do
    tab = Map.get(socket.assigns, :active_tab, "overview")

    socket
    |> StartOn.none()
    |> ensure_return_to()
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      contact_id: nil,
      contact: nil,
      load_error: nil,
      section_errors: [],
      company_name: nil,
      activities: [],
      mail: [],
      same_address: [],
      deals: [],
      active_tab: tab,
      show_edit: false,
      edit_form: nil,
      activity_form: nil,
      delete_error: nil
    )
  end

  # ADR-045 §4.4 — WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be written, and the page is re-resolved on every `handle_params`.
  def load(socket, org_id, contact_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, contact_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id, contact_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns[:contact_id])

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id, socket.assigns[:contact_id])

  defp load_refused(socket, org_id, contact_id) do
    socket
    |> StartOn.none()
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      contact_id: contact_id,
      contact: nil,
      load_error: nil,
      section_errors: [],
      company_name: nil,
      activities: [],
      mail: [],
      same_address: [],
      deals: [],
      active_tab: Map.get(socket.assigns, :active_tab, "overview"),
      show_edit: false,
      edit_form: nil,
      activity_form: nil,
      delete_error: nil
    )
  end

  defp load_for(socket, org_id, contact_id, scope) do
    mount = socket.assigns.samen_mount

    # A FAILED read is not "not found" (WP6): `load_error` names it and the page shows the kit
    # error state with a retry; `contact == nil` with no `load_error` is a genuinely missing
    # record and keeps its 404 copy. Each secondary read fails on its own (`section_errors`).
    {contact, load_error} =
      if contact_id do
        case Reads.get_contact_result(mount, scope, contact_id) do
          {:ok, person} -> {person, nil}
          {:error, :unavailable} -> {nil, Guard.message()}
          {:error, _not_found} -> {nil, nil}
        end
      else
        {nil, nil}
      end

    {activities, mail, deals, company_name, section_errors} =
      if contact do
        {acts, e1} = section(Reads.activities_for_person_result(mount, scope, contact_id), [], :activity)
        # T74 §I1: synced mailbox messages (both directions) share this timeline.
        # `[]` when no Mailbox scope is mounted — the honest absence.
        {mail, e2} = mail_section(Reads.mail_for_person_result(mount, scope, contact_id))

        {d, e3} =
          if contact.company_id,
            do: section(Reads.opportunities_for_company_result(mount, scope, contact.company_id), [], :deals),
            else: {[], []}

        {name, e4} =
          if contact.company_id,
            do: company_name(mount, scope, contact.company_id),
            else: {nil, []}

        {acts, mail, d, name, Enum.uniq(e1 ++ e2 ++ e3 ++ e4)}
      else
        {[], [], [], nil, []}
      end

    # a failed read says nothing here and is reported
    same_address = if contact, do: Guard.value(Reads.contacts_with_same_address_result(mount, scope, contact_id), []), else: []

    tab = Map.get(socket.assigns, :active_tab, "overview")

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      contact_id: contact_id,
      contact: contact,
      load_error: load_error,
      section_errors: section_errors,
      company_name: company_name,
      activities: activities,
      mail: mail,
      same_address: same_address,
      deals: deals,
      active_tab: tab,
      edit_form: contact && edit_form(contact, scope),
      activity_form: activity_form(mount, scope),
      delete_error: nil
    )
    |> assign_new(:show_edit, fn -> false end)
    |> StartOn.offer(Mount.resource(mount, Person), contact && contact.id)
  end

  # The person's role or id changed while the page was open (`Samen.Web.TenantActor.recheck_event/3`): a form built at
  # load holds the scope it was built with, so it is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope} = assigns} = socket) do
    assign(socket, edit_form: assigns[:contact] && edit_form(assigns.contact, scope), activity_form: activity_form(mount, scope))
  end

  # The edit form is built over the PLANE-RESOLVED record (the same PiiResolution
  # chokepoint every read surface uses): on the tenant plane `full_name` is the clear
  # value, on the operator plane it is `%Masked{}` — which the form fields render as the
  # read-only •••• placeholder. This module never unwraps a %Masked{} and never calls
  # the vault.
  defp edit_form(contact, scope) do
    contact
    |> AshPhoenix.Form.for_update(:update, scope: scope, context: Samen.OperatorFields.person_context())
    |> to_form()
  end

  defp operator_params(socket, params), do: OperatorFields.params(Mount.resource(socket.assigns.samen_mount, Person), params)

  # The log-activity composer writes a canonical Work Task (ADR-041 §6.1) — the CRM
  # timeline is a client of the Work scope through the generic object-ref anchor. The
  # Task resource is derived from this CRM mount's host root (Reads.work_task_resource/1).
  # A host without the Work scope has no Task resource: no composer form is built (nil), the page renders without it.
  defp activity_form(mount, scope) do
    case Reads.work_task_resource(mount) do
      nil ->
        nil

      task ->
        task
        |> AshPhoenix.Form.for_create(:create, scope: scope, as: "activity")
        |> to_form()
    end
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # `{name, section_errors}`: the company is header decoration, so a failed read names itself
  # (`:company`) instead of silently dropping the "· Company" chip.
  defp company_name(mount, scope, company_id) do
    case Reads.get_company_result(mount, scope, company_id) do
      {:ok, company} -> {company.name, []}
      {:error, :unavailable} -> {nil, [:company]}
      {:error, _not_found} -> {nil, []}
    end
  end

  # A tagged read result as `{value, errors}`: the value (or `default`) and `[section]` iff the
  # read FAILED. A denial is not a failure (same empty value as ever).
  # The messages of a mailbox need the member role; a viewer reads the rest of the timeline and is told what is not in it.
  defp mail_section({:error, :forbidden}), do: {[], [:mail_closed]}
  defp mail_section(result), do: section(result, [], :activity)

  defp section({:ok, value}, _default, _section), do: {value, []}
  defp section({:error, :unavailable}, default, section), do: {default, [section]}
  defp section({:error, _denied}, default, _section), do: {default, []}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-contact">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_contacts} return_to={@return_to} />
        </:sidebar>

        <.topbar title={contact_name(@contact) |> to_title()} crumbs={crumbs(@samen_mount, @org_id, contact_name(@contact) |> to_title())}>
          <:actions>
            <a href={contacts_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">
              <span class="i">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M19 12H5M12 5l-7 7 7 7" />
                </svg>
              </span>
              {gettext("Back to contacts")}
            </a>
            <.button :if={@can_write and @contact != nil} phx-click="edit_contact" id="edit-contact">
              {gettext("Edit contact")}
            </.button>
            <.delete_confirm
              :if={@can_write and @contact != nil}
              id="delete-contact"
              message={gettext("Delete this contact? This cannot be undone.")}
              phx-click="delete_contact"
              phx-value-id={@contact && @contact.id}
            />
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Contact")} nothing={gettext("there is no contact to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>
          <div :if={StartOn.shown?(@start_on, @can_admin)} class="wrap" style="margin-bottom:0"><StartOn.start_on start_on={@start_on} admin={@can_admin} /></div>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <%= if @contact == nil do %>
            <div class="wrap">
              <%= if @load_error do %>
                <.error_state body={@load_error} retry_event="retry_load" />
              <% else %>
                <div class="card" style="padding:22px 20px;color:var(--muted)">{gettext("Contact not found.")}</div>
              <% end %>
            </div>
          <% else %>
            <div class="wrap" style="margin-bottom:0">
              <div class="card" id="contact-header" style="padding:18px 20px;display:flex;align-items:center;gap:14px;flex-wrap:wrap">
                <div class="av" style="width:46px;height:46px;border-radius:50%;background:#DDE7F5;color:#3B4CCA;font-size:15px;font-weight:700;display:flex;align-items:center;justify-content:center;flex-shrink:0">
                  {contact_initials(@contact)}
                </div>
                <div style="flex:1;min-width:0">
                  <h1 class="c-full-name" style="font-weight:600;font-size:18px;color:#2a2b35;margin:0 0 2px">
                    {render_full_name(@contact.full_name, @contact.display_name)}
                  </h1>
                  <div style="font-size:12px;color:var(--muted);display:flex;gap:10px;flex-wrap:wrap;align-items:center">
                    <span class="c-title">{@contact.job_title || "—"}</span>
                    <span :if={@company_name}>· {@company_name}</span>
                    <span :if={:company in @section_errors} class="c-company-unavailable">{gettext("· company unavailable")}</span>
                    <.lifecycle_pill stage={lifecycle_stage(@contact)} />
                    <.social_links custom={@contact.custom} />
                  </div>
                </div>
                <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
                  <span class="c-email" style="font-size:12px;color:var(--muted)">{render_email(@contact.emails)}</span>
                  <span class="c-phone" style="font-size:12px;color:var(--muted)">{render_phone(@contact.phones)}</span>
                </div>
              </div>
              <div style="padding:6px 20px 0;font-size:11px;color:var(--muted)">{gettext("· name / email / phone via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</div>
            </div>

            <div class="wrap" style="margin-bottom:0;padding-top:8px">
              <.tabs>
                <.tab label={gettext("Overview")} href={"?org=#{@org_id}&tab=overview"} active={@active_tab == "overview"} />
                <.tab label={gettext("Activity")} href={"?org=#{@org_id}&tab=activity"} active={@active_tab == "activity"} />
                <.tab label={gettext("Deals")} href={"?org=#{@org_id}&tab=deals"} active={@active_tab == "deals"} />
              </.tabs>
            </div>

            <%= case @active_tab do %>
              <% "activity" -> %>
                <div :if={:activity in @section_errors} class="wrap" id="activity-pane">
                  <.error_state body={Guard.message()} retry_event="retry_load" />
                </div>
                <div :if={:activity not in @section_errors} class="wrap" id="activity-pane">
                  <p :if={:mail_closed in @section_errors} id="mail-needs-member" class="lane" style="margin:0 0 8px">
                    {gettext("Emails of a connected mailbox are not shown: reading them needs at least the member role.")}
                  </p>
                  <p :if={@same_address != []} id="same-address" class="lane" style="margin:0 0 8px">
                    {gettext("Another contact has the same email address, so the emails from it are shown with neither:")}
                    <span :for={other <- @same_address} class="same-address-contact">
                      <.link navigate={"#{Samen.Web.Mount.label(@samen_mount, :crm_path, "/crm")}/contacts/#{other.id}?org=#{@org_id}"}>{other.display_name}</.link>
                    </span>
                  </p>
                  <div class="card" style="padding:8px 4px 12px">
                    <.timeline
                      entries={merge_timeline(timeline_entries(@activities), mail_timeline_entries(@mail))}
                      empty={gettext("No activity yet — log the first call or note below.")}
                    >
                      <:composer :if={composer?(@samen_mount) and not is_nil(@activity_form)}>
                        {activity_composer(assigns)}
                      </:composer>
                    </.timeline>
                  </div>
                </div>
              <% "deals" -> %>
                <div class="wrap" id="deals-pane">
                  <%= cond do %>
                    <% :deals in @section_errors -> %>
                      <.error_state body={Guard.message()} retry_event="retry_load" />
                    <% @deals == [] -> %>
                      <.empty_state
                        class="deals-empty"
                        icon="◇"
                        title={gettext("No deals yet.")}
                        body={gettext("Deals linked to this contact's company appear here — start one from the Pipeline.")}
                      />
                    <% true -> %>
                    <.data_table>
                      <:head>
                        <th style="width:50%">{gettext("Deal")}</th>
                        <th style="width:22%">{gettext("Stage")}</th>
                        <th style="width:14%">{gettext("Status")}</th>
                        <th style="width:14%">{gettext("Value")}</th>
                      </:head>
                      <tr :for={opp <- @deals} class="deal-row" id={"deal-#{opp.id}"}>
                        <td style="font-weight:500;color:#3a3b45">{opp.name}</td>
                        <td style="color:var(--muted)">{stage_label(opp)}</td>
                        <td><.pill variant={opp_status_variant(opp.status)}>{Samen.UI.Names.name(opp.status)}</.pill></td>
                        <td style="color:var(--muted)">{dollars(opp.value)}</td>
                      </tr>
                    </.data_table>
                    <.list_cut shown={@deals} />
                  <% end %>
                </div>
              <% _ -> %>
                <div class="wrap" id="overview-pane">
                  <div class="card" style="padding:20px">
                    <div class="gtitle" style="margin-bottom:16px"><h3>{gettext("Contact details")}</h3></div>
                    <table style="width:100%;font-size:13px;border-collapse:collapse">
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted);width:160px">{gettext("Name (🔒 PII)")}</td>
                        <td style="padding:10px 0" class="ov-name">{render_full_name(@contact.full_name, @contact.display_name)}</td>
                      </tr>
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Email (🔒 PII)")}</td>
                        <td style="padding:10px 0" class="ov-email">{render_email(@contact.emails)}</td>
                      </tr>
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Phone (🔒 PII)")}</td>
                        <td style="padding:10px 0" class="ov-phone">{render_phone(@contact.phones)}</td>
                      </tr>
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Title")}</td>
                        <td style="padding:10px 0">{@contact.job_title || "—"}</td>
                      </tr>
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Company")}</td>
                        <td style="padding:10px 0">{@company_name || "—"}</td>
                      </tr>
                      <tr style="border-bottom:1px solid var(--border)">
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Lifecycle stage")}</td>
                        <td style="padding:10px 0"><.lifecycle_pill stage={lifecycle_stage(@contact)} /> {if lifecycle_stage(@contact) == nil, do: "—", else: ""}</td>
                      </tr>
                      <tr>
                        <td style="padding:10px 0;color:var(--muted)">{gettext("Social")}</td>
                        <td style="padding:10px 0"><.social_links custom={@contact.custom} /></td>
                      </tr>
                    </table>
                    <OperatorFields.more_fields resource={Mount.resource(@samen_mount, Person)} record={@contact} />
                  </div>
                </div>
            <% end %>

            <%!-- The edit modal renders on BOTH planes (AC-G1-7): on the operator plane the
                 vaulted full_name arrives as %Masked{} and renders the read-only ••••
                 placeholder with NO name attribute — masking is by construction of the
                 value, never a plane branch here. Non-vaulted fields stay editable; the
                 kernel (OrgScope + Samen.Pii.WriteGuard) enforces the write rules. --%>
            <.modal :if={@show_edit and @edit_form != nil} id="edit-contact-modal" title={gettext("Edit contact")} on_cancel="cancel_edit">
              <.simple_form :let={f} for={@edit_form} id="edit-contact-form" phx-change="validate_edit" phx-submit="save_edit">
                <%!-- display_name is deliberately NOT on this form: it is a non-vaulted
                     attribute that duplicates the person's name, and echoing it into an
                     editable input would leak the name on the operator plane (the A2
                     ContactEditLive fixture set this posture). --%>
                <.full_name_field field={f[:full_name]} label={gettext("Full name (🔒 PII)")} />
                <.form_field field={f[:job_title]} label={gettext("Job title")} />
                <OperatorFields.inputs resource={Mount.resource(@samen_mount, Person)} form={f} />
                <:actions>
                  <.button variant="primary" type="submit">{gettext("Save contact")}</.button>
                  <.button type="button" phx-click="cancel_edit">{gettext("Cancel")}</.button>
                </:actions>
              </.simple_form>
            </.modal>
          <% end %>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # The log-activity composer (rendered in the timeline's :composer slot; tenant plane
  # only) — the A2 kit form: AshPhoenix.Form-backed simple_form/form_field with inline
  # errors (AC-G1-2). Activity fields are non-PII (bounded enum + free-text metadata).
  defp activity_composer(assigns) do
    ~H"""
    <div style="padding:14px 16px;border-bottom:1px solid var(--border)">
      <.simple_form :let={f} for={@activity_form} id="log-activity-form" phx-change="validate_activity" phx-submit="log_activity">
        <.form_field
          field={f[:kind]}
          label={gettext("Type")}
          type="select"
          options={[{gettext("Note"), "note"}, {gettext("Call"), "call"}, {gettext("Email"), "email"}, {gettext("Meeting"), "meeting"}, {gettext("Task"), "task"}]}
        />
        <.form_field field={f[:title]} label={gettext("Subject")} placeholder={gettext("Subject (e.g. Check call — ETA confirmed)")} />
        <.form_field field={f[:body]} label={gettext("Details")} type="textarea" rows="2" placeholder={gettext("Details…")} />
        <:actions>
          <.button variant="primary" type="submit">{gettext("Log activity")}</.button>
        </:actions>
      </.simple_form>
    </div>
    """
  end

  # -- helpers (MASKING INVARIANT) -------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("CRM"), gettext("Contacts"), leaf]

  # The composer is tenant-plane only (ADR-011 §6.3): an operator never authors into a
  # tenant's timeline. Hidden on the operator plane; the plane note already signals it.
  defp composer?(%Mount{plane: %{kind: :operator}}), do: false
  defp composer?(_), do: true

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  defp contacts_path(mount, org_id), do: "#{crm_path(mount)}/contacts?org=#{org_id}"
  defp crm_path(mount), do: Mount.label(mount, :crm_path, "/crm")

  defp lifecycle_stage(%{custom: custom}) when is_map(custom), do: Map.get(custom, "lifecycle_stage")
  defp lifecycle_stage(_), do: nil

  defp contact_name(nil), do: gettext("Contact")
  defp contact_name(%{full_name: full_name, display_name: display_name}),
    do: render_full_name(full_name, display_name)

  # The topbar title is a plain string; a masked name collapses to a neutral label there
  # (the header H1 carries the real masked sentinel).
  defp to_title(%Samen.Masked{}), do: gettext("Contact")
  defp to_title(str) when is_binary(str), do: str
  defp to_title(_), do: gettext("Contact")

  # Project the migrated/created Work Task onto the EXISTING timeline entry keys
  # (ADR-041 §6.1): task.kind → :type (drives the glyph via object.ex:206), task.title →
  # :subject, task.completed_at || inserted_at → :at, custom["author"] → :who. The
  # presentational `Samen.UI.Object.timeline/1` is UNCHANGED — same output shape.
  defp timeline_entries(tasks) do
    Enum.map(tasks, fn t ->
      %{
        id: t.id,
        type: t.kind,
        subject: t.title,
        body: t.body,
        status: t.status,
        at: t.completed_at || Map.get(t, :inserted_at),
        who: task_author(t)
      }
    end)
  end

  defp task_author(%{custom: custom}) when is_map(custom), do: Map.get(custom, "author")
  defp task_author(_), do: nil

  defp stage_label(%{__stage__: %{label: label}}) when is_binary(label), do: label
  defp stage_label(%{__stage__: %{name: name}}) when is_binary(name), do: name
  defp stage_label(_), do: "—"

  defp opp_status_variant(:open), do: "info"
  defp opp_status_variant(:won), do: "ok"
  defp opp_status_variant(:lost), do: "bad"
  defp opp_status_variant(:on_hold), do: "warn"
  defp opp_status_variant(_), do: "mut"

  # ADR-036 §4.5(3): opp.value is now the Money composite (dollars(opp.value)).
  defp dollars(%Money{} = money), do: Samen.Format.cents(money)
  defp dollars(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  defp dollars(_), do: Samen.Format.cents(0)

  # PII renderers — copied in posture from ContactsLive (render %Masked{} as-is).

  defp contact_initials(%{full_name: name}) when opaque(name), do: "··"

  defp contact_initials(%{full_name: name, display_name: display_name}),
    do: contact_initials_of(name, display_name)

  defp contact_initials_of(name, _display_name) when is_binary(name) do
    label =
      case Jason.decode(name) do
        {:ok, %{"first" => first, "last" => last}} -> String.trim("#{first} #{last}")
        _ -> name
      end

    initials(label)
  end

  defp contact_initials_of(nil, display_name) when is_binary(display_name), do: initials(display_name)
  defp contact_initials_of(_, _), do: "??"

  defp initials(label) do
    label
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join("", &String.slice(&1, 0, 1))
    |> String.upcase()
  end

  # Vault-routed cells delegate to the ONE masking-aware formatter, `FieldValue`: a
  # %Masked{} (operator plane) or a replay %Placeholder{} (ADR-052 player) passes through
  # AS-IS and renders its own text (••••, [erased], …) — never "—", which means "no value".
  defp render_full_name(name, display_name), do: FieldValue.full_name(name, display_name)
  defp render_email(emails), do: FieldValue.email(emails)
  defp render_phone(phones), do: FieldValue.phone(phones)
end
