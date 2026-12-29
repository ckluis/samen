defmodule Samen.Web.CRM.ContactsLive do
  @moduledoc """
  Framework CRM / Contacts page — 🔒 PII: person name, email, phone (ADR-009).

  Reads the host's `<namespace>.Person` via `Samen.Web.CRM.Reads.contacts/2`. `full_name`,
  `emails`, `phones` are vault-routed PII resolved through `Samen.Api.PiiResolution`:

    * TENANT plane — the org reads its OWN contacts in CLEAR.
    * OPERATOR / impersonation plane — the SAME fields render `%Masked{}` (→ ••••). The
      resolver is the SINGLE vault chokepoint; this page introduces NO plaintext bypass.

  The page renders whatever value the resolver returns. A `%Samen.Masked{}` renders `••••`
  via `Phoenix.HTML.Safe`. This LiveView NEVER calls `Samen.Vault.reveal/3`, NEVER unwraps a
  vault token out of a `%Masked{}`, and has NO "show plaintext" branch.

  ## A2 retrofit — the contract smoke proof

  This is the FIRST framework list on the `ListLive` + `list_view/1` contract (ADR-016
  §2/§3): `use Samen.Web.ListLive` + a `%Page{}`-returning bounded read
  (`Reads.contacts_page/3`) buys sort/filter/keyset-pagination/empty-state as KIT
  DEFAULTS — this view carries NO `handle_event/3` for list ergonomics and NO unbounded
  read. Both verticals inherit the retrofit through the `Samen.Web.Router.samen_crm`
  mount at 0 vertical lines.

  ## A3 write side — create + delete (AC-G1-1/2, MC-1/MC-2)

  "New contact" opens a `modal/1` hosting an `AshPhoenix.Form`-backed `simple_form/1`
  create; each row carries a `delete_confirm/1`. Write AFFORDANCES are offered on the
  tenant plane only (`Samen.Web.CRM.Live.writable?/1` — the composer posture); the
  ENFORCEMENT is the kernel's: OrgScope on every write and `Samen.Pii.WriteGuard`
  rejecting an operator-plane plaintext write to the vaulted `full_name` at the Ash
  write path (MC-1). The tenant's `full_name` submits through the vault write path —
  the same `Samen.Vault.Change` chokepoint as seeds (MC-2); this LiveView never sees
  a token and never unwraps a `%Masked{}`.
  """
  use Phoenix.LiveView

  import Samen.UI

  import Samen.Web.CRM.Live,
    only: [assign_mount: 2, crm_sidebar: 1, full_name_field: 1]

  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.FirstRun, only: [first_run_card: 1]
  import Samen.Web.ObjectRef.FieldValue, only: [opaque: 1]

  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  alias Samen.Web.CRM.Reads
  alias Samen.Web.Reads.Guard
  alias Samen.Web.CurrentOrg
  alias Samen.Web.FirstRun
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.ObjectRef.FieldValue
  alias Samen.Web.SampleData

  use Samen.Web.ListLive,
    resource: Person,
    reads: &Samen.Web.CRM.Reads.contacts_page/3,
    sortable: [:display_name, :job_title],
    filter_fields: [:display_name, :job_title],
    default_sort: {:display_name, :asc}
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> default_return_to()
    |> assign(no_org: no_org?(socket, nil), org_id: nil, company_options: [], more_companies: false)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
    |> assign(show_new: false, new_form: nil, first_run: false)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign_new(:sample_error, fn -> nil end)
  end

  # ADR-045 §4.4 — WHO acts: the scope is derived from the signed-in person's resolved membership
  # role (`Samen.Web.TenantActor`), never `Mount.scope/2`'s fixed `:member`. A denial or a failed
  # lookup is a STATE of the page: nothing is read, nothing can be written.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> default_return_to()
    |> assign(no_org: false, org_id: org_id, company_options: [], more_companies: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
    |> assign(show_new: false, new_form: nil, first_run: false)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign_new(:sample_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount
    {companies, more_companies} = Reads.company_choices_result(mount, scope) |> Samen.Web.Reads.Guard.value({[], false})

    socket
    |> default_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      company_options: Enum.map(companies, &{&1.name, &1.id}),
      more_companies: more_companies,
      # AC-G5-2: the tenant first-run checklist — zero rows across the CRM core
      # resources. FALSE by construction on the operator plane (FirstRun).
      first_run: FirstRun.first_run?(mount, org_id, scope)
    )
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign_new(:sample_error, fn -> nil end)
    |> assign(new_form: new_contact_form(mount, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("new_contact", _params, socket) do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_contact_form(mount, scope))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # The create submit. `org_id` is the server-side fact, never client input. The vaulted
  # `full_name` arrives as the nested `%{"first" => _, "last" => _}` map the composite
  # type casts; on the tenant plane the write routes through the vault (MC-2), on the
  # operator plane `Samen.Pii.WriteGuard` REJECTS it at the write path (MC-1) and the
  # error renders inline — this LiveView adds no policy of its own.
  def handle_event("save_new", %{"form" => params}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns
    # WS-B / G12 (design §4.2): capture the first-run state BEFORE the create (the org is
    # non-empty afterwards) so the framework choke point can emit the empty→non-empty
    # `first_run.completed` alongside `record.created`. Best-effort — never affects the write.
    was_first_run? = FirstRun.first_run?(mount, org_id, acting)

    case Guard.submit_form(:crm_save_contact, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, person} ->
        FirstRun.emit_record_created(mount, org_id, was_first_run?,
          resource: Person,
          entity_ref: person.id
        )

        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that contact")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  # AC-G5-3: the in-app sample-data offer. ENFORCEMENT lives in SampleData.load/2
  # (tenant plane only · disabled-in-prod-unless-flagged · idempotent · audited ·
  # vault write path) — this handler only relays and re-reads. A refusal is
  # SURFACED (fail-honest), never swallowed.
  def handle_event("load_sample_data", _params, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    # `SampleData.load/3` seeds as the acting person and refuses anyone below `:admin` itself (an org-wide load is an
    # admin's); the offer is shown to an admin only (`:can_admin`).
    case SampleData.load(mount, org_id, scope) do
      {:ok, _} ->
        {:noreply, load(assign(socket, sample_error: nil), org_id)}

      {:error, :forbidden} ->
        {:noreply, assign(socket, sample_error: gettext("Loading sample data needs an admin role."))}

      _refused ->
        {:noreply, assign(socket, sample_error: gettext("Sample data is not available here."))}
    end
  end

  # ADR-040 §5.9/T37c: `Person` is `archivable true`, so `Reads.delete_contact/3`'s
  # `Ash.destroy/2` now rides the default SOFT destroy (T36) — this sets
  # `archived_at` rather than removing the row (INV-1: the archived row still
  # masks its vault fields per plane, unchanged by this handler). No cascade is
  # declared for CRM (§5.4), so linked attachments are untouched and the destroy
  # is never refused on their account; any `{:error, _}` here is a genuine
  # failure (e.g. an authorization denial), not the old FK-refusal case.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Reads.delete_contact(mount, scope, id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, delete_error: gettext("Could not delete this contact."))}
    end
  end

  # The person's role or id changed while the page was open (`Samen.Web.TenantActor.recheck_event/3`): a form built at
  # load holds the scope it was built with, so it is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket),
    do: assign(socket, new_form: new_contact_form(mount, scope))

  defp new_contact_form(mount, scope) do
    Mount.resource(mount, Person)
    |> AshPhoenix.Form.for_create(:create, scope: scope, context: Samen.OperatorFields.person_context())
    |> to_form()
  end

  defp with_org(params, socket) do
    socket.assigns.samen_mount |> Mount.resource(Person) |> OperatorFields.params(params) |> Map.put("org_id", socket.assigns.org_id)
  end

  defp no_org?(socket, org_id), do: CurrentOrg.no_org?(socket.assigns[:samen_mount], org_id)

  defp default_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to),
      do: socket,
      else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="crm-contacts">
      <.app_shell>
        <:sidebar>
          <.crm_sidebar mount={@samen_mount} org_id={@org_id} active={:crm_contacts} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Contacts")} crumbs={crumbs(@samen_mount, @org_id, gettext("Contacts"))}>
          <:actions>
            <.button :if={not @no_org} phx-click="toggle_archived" id="toggle-archived-contacts">
              {if @list_state.show_archived, do: gettext("Hide archived"), else: gettext("Show archived")}
            </.button>
            <.button :if={@can_write and not @no_org} variant="primary" phx-click="new_contact" id="new-contact">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New contact")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Contacts")} nothing={gettext("there are no contacts to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("CRM org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div :if={@sample_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="sample-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@sample_error}
            </div>
          </div>

          <div :if={@first_run and @can_write} class="wrap" style="margin-bottom:0">
            <.first_run_card
              create_event="new_contact"
              create_label={gettext("Add your first contact")}
              sample?={SampleData.offer?(@samen_mount) and @can_admin}
            />
          </div>

          <div class="wrap">
            <div id="contacts-panel">
              <div class="gtitle">
                <h3>{gettext("Contacts")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· name / email / phone via PiiResolution · %{plane_note}", plane_note: plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="contacts"
                page={@page}
                state={@list_state}
                error={@list_error}
                retry_event="list_retry"
                row_class="contact-row"
                filter_placeholder={gettext("Filter contacts…")}
                empty_text={gettext("No contacts yet.")}
                empty_icon="◉"
                empty_body={gettext("Contacts are your people book — names, emails, and phones, all vault-protected.")}
              >
                <:empty_actions :if={@can_write}>
                  <.button variant="primary" phx-click="new_contact" id="empty-new-contact">{gettext("New contact")}</.button>
                </:empty_actions>
                <:empty_sample :if={@can_admin and SampleData.offer?(@samen_mount)}>
                  <.button phx-click="load_sample_data" id="load-sample-data">{gettext("Load sample data")}</.button>
                </:empty_sample>
                <:head>
                  <.sort_header field={:display_name} label={gettext("Name")} sort={@list_state.sort} width="24%" />
                  <th scope="col" style="width:20%">{gettext("Email")}</th>
                  <th scope="col" style="width:14%">{gettext("Phone")}</th>
                  <th scope="col" style="width:20%">{gettext("Company")}</th>
                  <.sort_header field={:job_title} label={gettext("Title")} sort={@list_state.sort} width="14%" />
                  <th :if={@can_write} scope="col" style="width:8%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={p}>
                  <td class="p-name">
                    <a href={contact_path(@samen_mount, @org_id, p.id)} style="display:flex;align-items:center;gap:8px;text-decoration:none">
                      <div class="av" style="width:28px;height:28px;border-radius:50%;background:#DDE7F5;color:#3B4CCA;font-size:10px;font-weight:700;display:flex;align-items:center;justify-content:center;flex-shrink:0">
                        {contact_initials(p.full_name, p.display_name)}
                      </div>
                      <span class="p-full-name" style="font-weight:500;color:#3B4CCA">
                        {render_full_name(p.full_name, p.display_name)}
                      </span>
                    </a>
                  </td>
                  <td class="p-email" style="font-size:12px;color:var(--muted)">
                    {render_email(p.emails)}
                  </td>
                  <td class="p-phone" style="font-size:12px;color:var(--muted)">
                    {render_phone(p.phones)}
                  </td>
                  <td class="p-company" style="color:var(--muted)">{Reads.company_name(p) || "—"}</td>
                  <td class="p-title" style="color:var(--muted);font-size:12px">{p.job_title || "—"}</td>
                  <td :if={@can_write} class="p-actions">
                    <%= if Map.get(p, :archived_at) do %>
                      <.pill variant="mut">{gettext("archived")}</.pill>
                      <.button phx-click="restore" phx-value-id={p.id} class="restore-contact">{gettext("Restore")}</.button>
                    <% else %>
                      <.delete_confirm phx-click="delete" phx-value-id={p.id} />
                    <% end %>
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_write} id="new-contact-modal" title={gettext("New contact")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-contact-form" phx-change="validate_new" phx-submit="save_new">
              <.full_name_field field={f[:full_name]} label={gettext("Full name (🔒 PII)")} />
              <.form_field field={f[:display_name]} label={gettext("Display name")} />
              <.form_field field={f[:job_title]} label={gettext("Job title")} />
              <.form_field
                field={f[:company_id]}
                label={gettext("Company")}
                type="select"
                prompt={gettext("No company")}
                options={@company_options}
              />
              <p :if={@more_companies} class="list-cut" style="font-size:12px;color:var(--muted)">{gettext("The first %{count} companies by name are listed; there are more.", count: length(@company_options))}</p>
              <OperatorFields.inputs resource={Mount.resource(@samen_mount, Person)} form={f} />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save contact")}</.button>
                <.button type="button" phx-click="cancel_new">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>
          </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers (MASKING INVARIANT) -------------------------------------------
  #
  # These helpers render ALREADY-RESOLVED values from PiiResolution. They NEVER unwrap a
  # %Masked{} or call the vault. A %Masked{} is returned AS-IS so it renders •••• through
  # Phoenix.HTML.Safe. Only a plaintext string is reshaped.

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("CRM"), leaf]

  defp contact_path(mount, org_id, id),
    do: "#{Mount.label(mount, :crm_path, "/crm")}/contacts/#{id}?org=#{org_id}"

  defp plane_note(%Mount{plane: %{kind: :operator}}), do: gettext("operator plane · masked")
  defp plane_note(_), do: gettext("your org in the clear")

  # Vault-routed cells delegate to the ONE masking-aware formatter, `FieldValue`: a
  # %Masked{} (operator plane) or a replay %Placeholder{} (ADR-052 player) passes through
  # AS-IS and renders its own text (••••, [erased], …) — never "—", which means "no value".
  defp render_full_name(name, display_name), do: FieldValue.full_name(name, display_name)

  defp contact_initials(name, _display_name) when opaque(name), do: "··"

  defp contact_initials(name, _display_name) when is_binary(name) do
    label =
      case Jason.decode(name) do
        {:ok, %{"first" => first, "last" => last}} -> String.trim("#{first} #{last}")
        _ -> name
      end

    initials(label)
  end

  defp contact_initials(nil, display_name) when is_binary(display_name), do: initials(display_name)
  defp contact_initials(_, _), do: "??"

  defp initials(label) do
    label
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join("", &String.slice(&1, 0, 1))
    |> String.upcase()
  end

  defp render_email(emails), do: FieldValue.email(emails)
  defp render_phone(phones), do: FieldValue.phone(phones)
end
