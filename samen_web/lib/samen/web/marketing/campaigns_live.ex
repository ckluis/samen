defmodule Samen.Web.Marketing.CampaignsLive do
  @moduledoc """
  Framework Marketing / Campaigns list (`/marketing/campaigns`) — ADR-011 §7.2.

  A campaigns/sequences list over the host's `<ns>.Campaign`. Non-PII (campaign rows
  carry only name/status/schedule). Each row links to `CampaignLive` (compose + send).

  ## A3 retrofit — ListLive + CRUD (marketing batch)

  The list rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  `Reads.campaigns_page/3` buys sort/filter/keyset-pagination/empty-state as kit
  defaults (no unbounded `read!`, no list `handle_event/3` of its own). The
  per-campaign send count is an `Ash.count` DB aggregate attached by the reads fn, so
  it stays fresh across pagination. The write side (AC-G1-1/2): "New campaign" opens a
  `modal/1` hosting an `AshPhoenix.Form`-backed `simple_form/1` create (`name` is
  required — the inline-error path is real); each row carries a `delete_confirm/1`.
  Write affordances are offered on the tenant plane only
  (`:can_admin`, an admin on the tenant plane); enforcement stays in the kernel (OrgScope +
  admin role gate on every Campaign write). Send composition stays on `CampaignLive` —
  the ONLY send path remains `Reads.enqueue_send/3` (consent + suppression enforced).
  """
  use Phoenix.LiveView

  import Samen.UI

  import Samen.Web.Marketing.Live,
    only: [
      assign_mount: 2,
      marketing_sidebar: 1,
      marketing_path: 1,
      marketing_plane_note: 1
    ]

  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Marketing.Reads

  use Samen.Web.ListLive,
    resource: Campaign,
    reads: &Samen.Web.Marketing.Reads.campaigns_page/3,
    sortable: [:name, :status, :scheduled_at],
    filter_fields: [:name, :description],
    default_sort: {:name, :asc}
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
    |> ensure_return_to()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be written, and the page is re-resolved on every `handle_params`.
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

  # The person's role or id changed while the page was open: a form built at load holds the scope it was built with, so it
  # is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: acting}} = socket),
    do: assign(socket, new_form: new_campaign_form(mount, org_id, acting))

  defp load_refused(socket, org_id) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign_new(:delete_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id)
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign(new_form: new_campaign_form(mount, org_id, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("new_campaign", _params, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_campaign_form(mount, org_id, acting))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # `org_id` is the server-side fact, never client input. Campaign is non-PII; the
  # kernel's OrgScope + admin-role policies gate the write — this view adds no policy.
  def handle_event("save_new", %{"form" => params}, socket) do
    case Guard.submit_form(:marketing_save_campaign, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, _campaign} ->
        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that campaign")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  # ADR-040 §5.9 (T37d): Campaign adopted E6 soft-delete (`archivable true`) —
  # the default `:destroy` is now a soft archive (an UPDATE, never a DELETE),
  # so a linked `send` row can no longer FK-refuse this path (§5.4: no cascade
  # is declared for Marketing, and `send` is not itself archivable — archiving
  # a campaign simply leaves its `send` rows live and untouched). The
  # `{:error, _}` branch below stays as defensive fail-honest surfacing for any
  # OTHER failure (e.g. a not-found id, `Reads.delete_record/4`'s rescue
  # clause) — it is no longer reachable via a linked-send FK specifically.
  # Admin-gated by the kernel → the plane-preserving `write_scope/2`.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.delete_campaign(mount, TenantActor.write_scope(mount, org_id, acting), id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply,
         assign(socket,
           delete_error: gettext("Could not delete this campaign.")
         )}
    end
  end

  # Campaign writes are ADMIN-gated by the kernel (`RoleAtLeast :admin`); the form
  # scope is the acting person's own (`TenantActor.write_scope/3`).
  defp new_campaign_form(mount, org_id, acting) do
    Mount.resource(mount, Campaign)
    |> AshPhoenix.Form.for_create(:create, scope: TenantActor.write_scope(mount, org_id, acting), context: Samen.OperatorFields.person_context())
    |> to_form()
  end

  defp with_org(params, socket) do
    socket.assigns.samen_mount |> Mount.resource(Campaign) |> OperatorFields.params(params) |> Map.put("org_id", socket.assigns.org_id)
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="mkt-campaigns">
      <.app_shell>
        <:sidebar>
          <.marketing_sidebar mount={@samen_mount} org_id={@org_id} active={:marketing_campaigns} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Campaigns")} crumbs={crumbs(@samen_mount, @org_id, gettext("Campaigns"))}>
          <:actions>
            <a href={segments_path(@samen_mount, @org_id)} class="btn" style="text-decoration:none">{gettext("Segments")}</a>
            <.button :if={@can_admin and not @no_org} variant="primary" phx-click="new_campaign" id="new-campaign">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New campaign")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Campaigns")} nothing={gettext("there are no campaigns to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Marketing org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="wrap">
            <div id="campaigns">
              <div class="gtitle">
                <h3>{gettext("Campaigns & sequences")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· consent + suppression enforced on every send · %{plane_note}", plane_note: marketing_plane_note(@samen_mount))}</span>
              </div>

              <.list_view
                id="campaigns-list"
                page={@page}
                state={@list_state}
                row_class="campaign-row"
                filter_placeholder={gettext("Filter campaigns…")}
                empty_text={gettext("No campaigns yet.")}
                empty_icon="✉"
                empty_body={gettext("Campaigns send to a segment through the fail-honest delivery engine.")}
              >
                <:empty_actions :if={@can_admin}>
                  <.button variant="primary" phx-click="new_campaign" id="empty-new-campaign">{gettext("New campaign")}</.button>
                </:empty_actions>
                <:head>
                  <.sort_header field={:name} label={gettext("Campaign")} sort={@list_state.sort} width="30%" />
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="14%" />
                  <.sort_header field={:scheduled_at} label={gettext("Scheduled")} sort={@list_state.sort} width="20%" />
                  <th scope="col" style="width:12%">{gettext("Sends")}</th>
                  <th scope="col" style="width:14%"></th>
                  <th :if={@can_admin} scope="col" style="width:10%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={c}>
                  <td style="font-weight:500">
                    <a href={campaign_path(@samen_mount, @org_id, c.id)} style="color:#3B4CCA;text-decoration:none">{c.name}</a>
                    <div :if={c.description} style="font-size:12px;color:var(--muted)">{c.description}</div>
                  </td>
                  <td><.pill variant={status_variant(c.status)}>{Samen.UI.Names.name(c.status)}</.pill></td>
                  <td style="color:var(--muted);font-size:12px">{fmt_dt(c.scheduled_at)}</td>
                  <td class="campaign-sends" style="color:var(--muted)">{Map.get(c, :send_count, 0)}</td>
                  <td>
                    <a href={campaign_path(@samen_mount, @org_id, c.id)} class="btn" style="text-decoration:none;font-size:12px">{gettext("Compose")}</a>
                  </td>
                  <td :if={@can_admin} class="campaign-actions">
                    <.delete_confirm phx-click="delete" phx-value-id={c.id} />
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_admin} id="new-campaign-modal" title={gettext("New campaign")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-campaign-form" phx-change="validate_new" phx-submit="save_new">
              <.form_field field={f[:name]} label={gettext("Name")} />
              <.form_field field={f[:description]} label={gettext("Description")} type="textarea" />
              <OperatorFields.inputs resource={Mount.resource(@samen_mount, Campaign)} form={f} />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save campaign")}</.button>
                <.button type="button" phx-click="cancel_new">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>
          </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Marketing"), leaf]

  defp campaign_path(mount, org_id, id),
    do: "#{marketing_path(mount)}/campaigns/#{id}?org=#{org_id}"

  defp segments_path(mount, org_id), do: "#{marketing_path(mount)}/segments?org=#{org_id}"

  defp status_variant(:draft), do: "mut"
  defp status_variant(:scheduled), do: "info"
  defp status_variant(:sending), do: "warn"
  defp status_variant(:sent), do: "ok"
  defp status_variant(:paused), do: "warn"
  defp status_variant(:failed), do: "bad"
  defp status_variant(:cancelled), do: "bad"
  defp status_variant(_), do: "mut"

  defp fmt_dt(%DateTime{} = dt),
    do: Samen.Format.datetime(dt, zone_name: true)

  defp fmt_dt(_), do: "—"
end
