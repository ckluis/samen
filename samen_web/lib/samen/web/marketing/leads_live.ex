defmodule Samen.Web.Marketing.LeadsLive do
  @moduledoc """
  Framework Marketing / Leads lens (`/marketing/leads`) — the prospecting leads list
  (ADR-011 §8). A filtered CRM contacts read: the org's `<crm_ns>.Person` rows whose Tier-1
  `custom["lifecycle_stage"]` is in the early funnel (`lead → mql → sql`), rendered with the
  lifecycle pill + resolved email + a quick "Add to audience" affordance.

  ## Cross-domain read

  The Marketing mount's namespace is the host's Marketing domain, but leads live on the CRM
  `Person`. The host wires the CRM namespace onto the Marketing mount via the `:crm_namespace`
  label; this LiveView derives a CRM-kind mount (same repo + plane) to read contacts through
  the SAME `Samen.Web.CRM.Reads` (so PII is plane-resolved: tenant clear / operator ••••).
  If no `:crm_namespace` label is set, the leads list is empty (the lens is inert rather than
  crashing) — a host that wants the lens sets the label in its `samen_module_routes` call.

  ## MASKING INVARIANT

  Names/emails render through `Samen.Web.CRM.Reads` → `PiiResolution`. A `%Masked{}` renders
  `••••` verbatim; this LiveView has no plaintext bypass.

  ## A3 retrofit — ListLive over the bounded leads read

  The lens rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  `Samen.Web.CRM.Reads.leads_page/3` (lifecycle filter applied SERVER-SIDE before the
  keyset window) buys sort/filter/pagination/empty-state as kit defaults — the old
  unbounded `leads/2` read is gone from this surface. The lens is READ-ONLY by design:
  the domain defines no lead-specific write action (leads ARE CRM people; their CRUD
  lives on the CRM surfaces), so this page wires none.
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Marketing.Live, only: [assign_mount: 2, marketing_sidebar: 1, marketing_path: 1, marketing_plane_note: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.ObjectRef.FieldValue
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  use Samen.Web.ListLive,
    resource: Person,
    reads: &Samen.Web.CRM.Reads.leads_page/3,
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
    |> ensure_return_to()
    |> Samen.Web.ListLive.refuse()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil)
    |> assign(acting_scope: nil, actor_state: :ok)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  # ADR-045 §4.4 — WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`: the list's restore/bulk events write Person rows as that person. A denial or a
  # failed lookup is a STATE of the page (re-resolved on every `handle_params`): nothing is read, nothing is written.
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
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    socket = ensure_return_to(assign(socket, no_org: false, org_id: org_id))

    # The bounded read runs on the DERIVED CRM mount (same repo + plane, CRM namespace),
    # so PII resolves identically to the CRM pages. No :crm_namespace label → the lens
    # stays inert (an empty page), exactly as before.
    case crm_mount(mount) do
      nil -> assign(socket, page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
      crm -> init_list(socket, crm, scope)
    end
  end

  # List events (sort, filter, restore, ...) are the ListLive hook's and refuse themselves; any other event is refused
  # while nobody is acting.
  @impl true
  TenantActor.refuse_events()

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # Derive a CRM-kind mount from the Marketing mount + the host's `:crm_namespace` label.
  # Same repo, same plane (so PII resolves identically), CRM namespace for resource derivation.
  defp crm_mount(mount) do
    case Mount.label(mount, :crm_namespace, nil) do
      nil ->
        nil

      crm_ns when is_atom(crm_ns) ->
        Mount.new(:crm, crm_ns, mount.repo, plane: mount.plane, domain: crm_ns, labels: mount.labels)

      crm_ns when is_binary(crm_ns) ->
        ns = String.to_existing_atom(crm_ns)
        Mount.new(:crm, ns, mount.repo, plane: mount.plane, domain: ns, labels: mount.labels)
    end
  rescue
    _ -> nil
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mkt-leads">
      <.app_shell>
        <:sidebar>
          <.marketing_sidebar mount={@samen_mount} org_id={@org_id} active={:marketing_leads} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Leads")} crumbs={crumbs(@samen_mount, @org_id, gettext("Leads"))}>
          <:actions>
            <a href={segments_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">{gettext("Segments")}</a>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Leads")} nothing={gettext("there are no leads to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Marketing org: %{org_id}", org_id: @org_id)}</span>

          <div class="wrap">
            <div id="leads">
              <div class="gtitle">
                <h3>{gettext("Leads")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· lifecycle lead / mql / sql · name+email via PiiResolution · %{plane_note}", plane_note: marketing_plane_note(@samen_mount))}</span>
              </div>
              <.list_view
                id="leads-list"
                page={@page}
                state={@list_state}
                row_class="lead-row"
                filter_placeholder={gettext("Filter leads…")}
                empty_text={gettext("No leads in the early funnel yet.")}
                empty_icon="➤"
                empty_body={gettext("This lens surfaces contacts in the lead / MQL / SQL lifecycle stages — set a contact's lifecycle stage in CRM and it appears here.")}
              >
                <:head>
                  <.sort_header field={:display_name} label={gettext("Name")} sort={@list_state.sort} width="30%" />
                  <th scope="col" style="width:28%">{gettext("Email")}</th>
                  <.sort_header field={:job_title} label={gettext("Title")} sort={@list_state.sort} width="20%" />
                  <th scope="col" style="width:22%">{gettext("Stage")}</th>
                </:head>
                <:row :let={p}>
                  <td class="lead-name" style="font-weight:500">{render_full_name(p.full_name, p.display_name)}</td>
                  <td class="lead-email" style="font-size:12px;color:var(--muted)">{render_email(p.emails)}</td>
                  <td style="font-size:12px;color:var(--muted)">{p.job_title || "—"}</td>
                  <td><.lifecycle_pill stage={lifecycle_stage(p)} /></td>
                </:row>
              </.list_view>
            </div>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Marketing"), leaf]

  defp segments_path(mount, org_id), do: "#{marketing_path(mount)}/segments?org=#{org_id}"

  defp lifecycle_stage(%{custom: %{"lifecycle_stage" => stage}}) when is_binary(stage), do: stage
  defp lifecycle_stage(_), do: nil

  # PII renderers — render %Masked{} as-is (copied posture from ContactsLive).
  # Vault-routed cells delegate to the ONE masking-aware formatter, `FieldValue`: a
  # %Masked{} (operator plane) or a replay %Placeholder{} (ADR-052 player) passes through
  # AS-IS and renders its own text (••••, [erased], …) — never "—", which means "no value".
  defp render_full_name(name, display_name), do: FieldValue.full_name(name, display_name)
  defp render_email(emails), do: FieldValue.email(emails)
end
