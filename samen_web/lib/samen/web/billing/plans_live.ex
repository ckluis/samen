defmodule Samen.Web.Billing.PlansLive do
  @moduledoc """
  Framework Billing / Plans page — Tier-0 billing plans + prices config rows, host-agnostic
  (ADR-009). Plans/prices are non-PII config rows; this page introduces NO PII path.

  ## A3 retrofit — ListLive + sanctioned CRUD

  The list rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  `Reads.plans_page/3` buys sort/filter/keyset-pagination/empty-state as kit defaults
  (no unbounded `read!`, no list `handle_event/3` of its own). The page read brings the
  prices of the plans on the page (`Reads.plan_prices/1`). The write side (AC-G1-1/2, the sanctioned "plan
  changes"): "New plan" opens a `modal/1` hosting an `AshPhoenix.Form`-backed
  `simple_form/1` create (`name` is required — the inline-error path is real); each row
  carries an enable/disable toggle (the blueprint's `update: :*`) and a
  `delete_confirm/1` — which now soft-archives (ADR-040 §5.9/T37a: `Plan` is
  `archivable true`, so the default `:destroy` action is T36's soft-destroy; "delete"
  hides the row from the bounded list rather than a hard DB delete, and — no cascade
  declared for billing (§5.4) — a plan's linked prices/subscriptions are never
  refused, they simply stay live). Write affordances are offered on the tenant plane only
  (`:can_admin`, an admin on the tenant plane); enforcement stays in the kernel — Plan
  writes are ADMIN-gated (`RoleAtLeast :admin`) and run with the acting person's own scope
  (`Samen.Web.TenantActor.write_scope/3`).
  """
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Billing.Live, only: [assign_mount: 2, billing_sidebar: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.Mount
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Billing.Reads
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard

  use Samen.Web.ListLive,
    resource: Plan,
    reads: &Samen.Web.Billing.Reads.plans_page/3,
    sortable: [:name, :interval, :enabled],
    filter_fields: [:name, :label],
    default_sort: {:name, :asc},
    # ADR-040 §5.8 (T37h) — Plan writes are RoleAtLeast :admin-gated (same elevation every
    # other write event here already applies via TenantActor.write_scope/3). The `(scope, socket)` elevator runs the
    # restore with the list's own scope (the acting person's role) on an armed tenant plane.
    write_scope: &Samen.Web.Billing.Reads.restore_admin_scope/2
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
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, section_errors: [])
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign(show_edit: false, edit_form: nil, edit_plan_id: nil)
    |> assign(show_ents: false, subscriptions: [], more_subscriptions: false, entitlements: [], more_entitlements: false)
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

  # The person's role or id changed while the page was open: the forms built hold the scope they were built with, so they
  # are built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, org_id: org_id, acting_scope: acting}} = socket) do
    socket = assign(socket, new_form: new_plan_form(mount, org_id, acting))

    case socket.assigns do
      %{edit_form: form, edit_plan_id: id} when form != nil and not is_nil(id) ->
        assign(socket, edit_form: edit_plan_form(mount, org_id, acting, find_plan(socket, id)))

      _ ->
        socket
    end
  end

  defp load_refused(socket, org_id) do
    socket
    |> Samen.Web.ListLive.refuse()
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id, section_errors: [])
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
    |> assign(show_new: false, new_form: nil)
    |> assign(show_edit: false, edit_form: nil, edit_plan_id: nil)
    |> assign(show_ents: false, subscriptions: [], more_subscriptions: false, entitlements: [], more_entitlements: false)
    |> assign_new(:delete_error, fn -> nil end)
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    # Each secondary read fails on its own (`section_errors`): none of them blanks the plan list.
    results = [
      subscriptions: Reads.subscription_choices_result(mount, scope),
      entitlements: Reads.granted_entitlements_result(mount, scope)
    ]

    {subscriptions, more_subscriptions} = Guard.value(results[:subscriptions], {[], false})
    {entitlements, more_entitlements} = Guard.value(results[:entitlements], {[], false})

    socket
    |> ensure_return_to()
    |> assign(no_org: false, org_id: org_id)
    |> assign(
      subscriptions: subscriptions,
      more_subscriptions: more_subscriptions,
      entitlements: entitlements,
      more_entitlements: more_entitlements,
      section_errors: for({key, result} <- results, Guard.unavailable?(result), do: key)
    )
    |> assign_new(:show_new, fn -> false end)
    |> assign_new(:show_edit, fn -> false end)
    |> assign_new(:edit_plan_id, fn -> nil end)
    |> assign_new(:show_ents, fn -> false end)
    |> assign_new(:delete_error, fn -> nil end)
    |> assign(new_form: new_plan_form(mount, org_id, scope))
    |> init_list(mount, scope)
    |> refresh_edit(mount, org_id, scope)
  end

  # The edit form is never kept across a load: it is built again from the plan as the page reads it NOW, with the scope of the
  # person acting now, or closed when the plan is not on this page (another organisation, archived, paged away). A form kept
  # with `assign_new` held the scope it was built with, so a demotion or an `?org=` switch followed by a submit used it.
  defp refresh_edit(%{assigns: %{edit_plan_id: id}} = socket, mount, org_id, scope) when is_binary(id) do
    case find_plan(socket, id) do
      nil -> assign(socket, show_edit: false, edit_plan_id: nil, edit_form: nil)
      plan -> assign(socket, edit_form: edit_plan_form(mount, org_id, scope, plan))
    end
  end

  defp refresh_edit(socket, _mount, _org_id, _scope), do: assign(socket, show_edit: false, edit_plan_id: nil, edit_form: nil)

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  # The kit error state's "Try again" (a failed prices / subscriptions / entitlements read).
  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket), do: {:noreply, load(socket, socket.assigns.org_id)}

  def handle_event("new_plan", _params, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_plan_form(mount, org_id, acting))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  # `org_id` is the server-side fact, never client input. Plans are non-PII config
  # rows; the kernel's OrgScope + admin role gate still apply — no LiveView policy.
  def handle_event("save_new", %{"form" => params}, socket) do
    case Guard.submit_form(:billing_save_plan, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, _plan} ->
        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that plan")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  # -- Edit plan (name/label/description/interval) — sanctioned update: :* ------

  def handle_event("edit_plan", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case find_plan(socket, id) do
      nil -> {:noreply, socket}
      plan -> {:noreply, assign(socket, show_edit: true, edit_plan_id: id, edit_form: edit_plan_form(mount, org_id, acting, plan))}
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, show_edit: false, edit_plan_id: nil)}
  end

  def handle_event("validate_edit", %{"form" => params}, socket) do
    {:noreply, assign(socket, edit_form: AshPhoenix.Form.validate(socket.assigns.edit_form, params))}
  end

  def handle_event("save_edit", %{"form" => params}, socket) do
    case Guard.submit_form(:billing_edit_plan, socket.assigns[:org_id], socket.assigns.edit_form, params) do
      {:ok, _plan} ->
        {:noreply, socket |> assign(show_edit: false, edit_plan_id: nil) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that plan")))}

      {:error, form} ->
        {:noreply, assign(socket, edit_form: form)}
    end
  end

  # Feature-map editing — each checkbox flips ONE bounded feature key in the plan's
  # `features` entitlement map via the sanctioned update: :* (fail-closed validated in
  # `Reads.update_plan/4`). Immediate persist keeps the map the source of truth.
  def handle_event("toggle_feature", %{"id" => id, "feature" => feature}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns
    current = normalize_features(find_plan(socket, id))

    features =
      if Map.has_key?(current, feature),
        do: Map.delete(current, feature),
        else: Map.put(current, feature, true)

    case Reads.update_plan(mount, TenantActor.write_scope(mount, org_id, acting), id, %{features: features}) do
      {:ok, _plan} ->
        # The form is never built here: this handler holds the scope it began with, and its own load may resolve another.
        # Naming the plan is enough - `load/2` builds the form from the page it reads now, with the scope acting now.
        {:noreply, load(assign(socket, delete_error: nil, edit_plan_id: id, show_edit: true), org_id)}

      {:error, _} ->
        {:noreply, assign(socket, delete_error: gettext("Could not update plan features."))}
    end
  end

  # -- Entitlement grant / revoke (per-subscription, bounded feature) ----------

  def handle_event("open_ents", _params, socket), do: {:noreply, assign(socket, show_ents: true)}
  def handle_event("cancel_ents", _params, socket), do: {:noreply, assign(socket, show_ents: false)}

  def handle_event("grant_ent", %{"subscription_id" => sub, "feature" => feature} = params, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    attrs =
      %{"subscription_id" => sub, "feature" => feature, "org_id" => org_id}
      |> put_expires(params["expires_at"])

    case Reads.grant_entitlement(mount, TenantActor.write_scope(mount, org_id, acting), attrs) do
      {:ok, _ent} -> {:noreply, load(assign(socket, delete_error: nil), org_id)}
      {:error, _} -> {:noreply, assign(socket, delete_error: gettext("Could not grant this entitlement."))}
    end
  end

  def handle_event("revoke_ent", %{"subscription_id" => sub, "feature" => feature}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns
    attrs = %{"subscription_id" => sub, "feature" => feature}

    case Reads.revoke_entitlement(mount, TenantActor.write_scope(mount, org_id, acting), attrs) do
      {:ok, _ent} -> {:noreply, load(assign(socket, delete_error: nil), org_id)}
      {:error, _} -> {:noreply, assign(socket, delete_error: gettext("Could not revoke this entitlement."))}
    end
  end

  # The sanctioned "plan change" edit — enable/disable via the blueprint's update: :*.
  def handle_event("toggle_plan", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.toggle_plan(mount, TenantActor.write_scope(mount, org_id, acting), id) do
      {:ok, _plan} -> {:noreply, load(assign(socket, delete_error: nil), org_id)}
      {:error, _} -> {:noreply, assign(socket, delete_error: gettext("Could not update this plan."))}
    end
  end

  # ADR-040 §5.9/T37a: `Plan` is `archivable true`, so `Reads.delete_plan/3`'s
  # `Ash.destroy/2` now rides the default SOFT destroy (T36) — this sets
  # `archived_at` rather than removing the row, so the plan simply drops out of the
  # default (archived-excluding) bounded read below. No cascade is declared for
  # billing (§5.4), so linked prices/subscriptions are untouched and the destroy is
  # never refused on their account; any `{:error, _}` here is a genuine failure
  # (e.g. an authorization denial), not the old FK-refusal case.
  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    case Reads.delete_plan(mount, TenantActor.write_scope(mount, org_id, acting), id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, delete_error: gettext("Could not delete this plan."))}
    end
  end

  defp new_plan_form(mount, org_id, acting) do
    Mount.resource(mount, Plan)
    |> AshPhoenix.Form.for_create(:create, scope: TenantActor.write_scope(mount, org_id, acting))
    |> to_form()
  end

  defp edit_plan_form(_mount, _org_id, _acting, nil), do: nil

  defp edit_plan_form(mount, org_id, acting, plan) do
    plan
    |> AshPhoenix.Form.for_update(:update, scope: TenantActor.write_scope(mount, org_id, acting))
    |> to_form()
  end

  defp find_plan(socket, id), do: Enum.find(socket.assigns.page.items, &(&1.id == id))

  defp normalize_features(%{features: features}) when is_map(features),
    do: Map.new(features, fn {k, v} -> {to_string(k), v} end)

  defp normalize_features(_), do: %{}

  defp put_expires(attrs, exp) when exp in [nil, ""], do: attrs
  defp put_expires(attrs, exp), do: Map.put(attrs, "expires_at", exp)

  defp with_org(params, socket), do: Map.put(params, "org_id", socket.assigns.org_id)

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="billing-plans">
      <.app_shell>
        <:sidebar>
          <.billing_sidebar mount={@samen_mount} org_id={@org_id} active={:billing_plans} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Plans")} crumbs={crumbs(@samen_mount, @org_id, gettext("Plans"))}>
          <:actions>
            <.button :if={not @no_org} phx-click="toggle_archived" id="toggle-archived-plans">
              {if @list_state.show_archived, do: gettext("Hide archived"), else: gettext("Show archived")}
            </.button>
            <.button :if={@can_admin and not @no_org} phx-click="open_ents" id="manage-entitlements">
              {gettext("Entitlements")}
            </.button>
            <.button :if={@can_admin and not @no_org} variant="primary" phx-click="new_plan" id="new-plan">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New plan")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Plans")} nothing={gettext("there are no plans to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Billing plans org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="wrap">
            <div id="plans">
              <div class="gtitle">
                <h3>{gettext("Billing Plans")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· Tier-0 config rows · admin-gated writes · no PII")}</span>
              </div>
              <.error_state :if={Enum.any?(@page.items, &(Reads.plan_prices(&1) == :unavailable))} class="prices-error" body={Guard.message()} retry_event="retry_load" />
              <.list_view
                id="plans-list"
                page={@page}
                state={@list_state}
                row_class="plan-row"
                filter_placeholder={gettext("Filter plans…")}
                empty_text={gettext("No plans yet.")}
                empty_icon="◫"
                empty_body={gettext("Plans define what your customers can subscribe to.")}
              >
                <:empty_actions :if={@can_admin}>
                  <.button variant="primary" phx-click="new_plan" id="empty-new-plan">{gettext("New plan")}</.button>
                </:empty_actions>
                <:head>
                  <.sort_header field={:name} label={gettext("Plan")} sort={@list_state.sort} width="20%" />
                  <th scope="col" style="width:14%">{gettext("Price")}</th>
                  <.sort_header field={:interval} label={gettext("Interval")} sort={@list_state.sort} width="12%" />
                  <.sort_header field={:enabled} label={gettext("Status")} sort={@list_state.sort} width="12%" />
                  <th scope="col" style="width:28%">{gettext("Entitlements")}</th>
                  <th :if={@can_admin} scope="col" style="width:14%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={plan}>
                  <td class="plan-name">
                    <div style="display:flex;align-items:center;gap:8px">
                      <div class="av" style={"width:28px;height:28px;border-radius:6px;background:#{plan_bg(plan.name)};color:#{plan_fg(plan.name)};font-size:10px;font-weight:700;display:flex;align-items:center;justify-content:center;flex-shrink:0"}>
                        {String.slice(plan.label || plan.name || "?", 0, 1) |> String.upcase()}
                      </div>
                      <div>
                        <div style="font-weight:600;color:#3a3b45">{plan.label || plan.name}</div>
                        <div style="font-size:11px;color:var(--muted)">{plan.description || plan.name}</div>
                      </div>
                    </div>
                  </td>
                  <td class="plan-price" style="font-weight:500;color:#3a3b45">
                    {primary_price(Reads.plan_prices(plan))}
                  </td>
                  <td class="plan-interval" style="color:var(--muted)">
                    {interval_label(plan.interval)}
                  </td>
                  <td class="plan-status">
                    <.pill variant={if plan.enabled, do: "ok", else: "mut"}>
                      {if plan.enabled, do: gettext("active"), else: gettext("disabled")}
                    </.pill>
                  </td>
                  <td class="plan-features">
                    <div style="display:flex;flex-wrap:wrap;gap:4px">
                      <span :for={feat <- plan_features(plan)} style="display:inline-block;font-size:11px;padding:2px 7px;background:#F3F4F6;border-radius:4px;color:#374151">
                        {feat}
                      </span>
                    </div>
                  </td>
                  <td :if={@can_admin} class="plan-actions">
                    <div style="display:flex;gap:6px;align-items:center">
                      <%= if Map.get(plan, :archived_at) do %>
                        <.pill variant="mut">{gettext("archived")}</.pill>
                        <.button phx-click="restore" phx-value-id={plan.id} class="restore-plan">{gettext("Restore")}</.button>
                      <% else %>
                        <.button phx-click="edit_plan" phx-value-id={plan.id} class="edit-plan">{gettext("Edit")}</.button>
                        <.button phx-click="toggle_plan" phx-value-id={plan.id}>
                          {if plan.enabled, do: gettext("Disable"), else: gettext("Enable")}
                        </.button>
                        <.delete_confirm phx-click="delete" phx-value-id={plan.id} />
                      <% end %>
                    </div>
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_admin} id="new-plan-modal" title={gettext("New plan")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-plan-form" phx-change="validate_new" phx-submit="save_new">
              <.form_field field={f[:name]} label={gettext("Name")} />
              <.form_field field={f[:label]} label={gettext("Label")} />
              <.form_field field={f[:description]} label={gettext("Description")} />
              <.form_field
                field={f[:interval]}
                label={gettext("Interval")}
                type="select"
                options={[{gettext("monthly"), "monthly"}, {gettext("annual"), "annual"}, {gettext("weekly"), "weekly"}, {gettext("daily"), "daily"}, {gettext("one-time"), "one_time"}]}
              />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save plan")}</.button>
                <.button type="button" phx-click="cancel_new">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>
          </.modal>

          <.modal
            :if={@show_edit and @edit_form != nil and @can_admin}
            id="edit-plan-modal"
            title={gettext("Edit plan")}
            on_cancel="cancel_edit"
          >
            <.simple_form :let={f} for={@edit_form} id="edit-plan-form" phx-change="validate_edit" phx-submit="save_edit">
              <.form_field field={f[:name]} label={gettext("Name")} />
              <.form_field field={f[:label]} label={gettext("Label")} />
              <.form_field field={f[:description]} label={gettext("Description")} />
              <.form_field
                field={f[:interval]}
                label={gettext("Interval")}
                type="select"
                options={[{gettext("monthly"), "monthly"}, {gettext("annual"), "annual"}, {gettext("weekly"), "weekly"}, {gettext("daily"), "daily"}, {gettext("one-time"), "one_time"}]}
              />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save changes")}</.button>
                <.button type="button" phx-click="cancel_edit">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>

            <div id="edit-plan-features" style="margin-top:14px;border-top:1px solid #E5E7EB;padding-top:12px">
              <div style="font-size:12px;font-weight:600;margin-bottom:8px">{gettext("Entitlements (feature map)")}</div>
              <% features = normalize_features(find_plan(assigns_socket(assigns), @edit_plan_id)) %>
              <div style="display:flex;flex-wrap:wrap;gap:8px">
                <label :for={feat <- Reads.feature_keys()} style="display:flex;align-items:center;gap:5px;font-size:12px;color:#374151">
                  <input
                    type="checkbox"
                    checked={Map.has_key?(features, to_string(feat))}
                    phx-click="toggle_feature"
                    phx-value-id={@edit_plan_id}
                    phx-value-feature={to_string(feat)}
                    data-feature={to_string(feat)}
                  />
                  {humanize_feature(feat)}
                </label>
              </div>
            </div>
          </.modal>

          <.modal :if={@show_ents and @can_admin} id="entitlements-modal" title={gettext("Subscription entitlements")} on_cancel="cancel_ents">
            <%= if :subscriptions in @section_errors or :entitlements in @section_errors do %>
              <.error_state class="entitlements-error" body={Guard.message()} retry_event="retry_load" />
            <% else %>
            <%= if @subscriptions == [] do %>
              <p style="font-size:12px;color:var(--muted)">{gettext("No subscriptions to entitle yet.")}</p>
            <% else %>
              <form id="grant-entitlement-form" phx-submit="grant_ent" style="display:flex;flex-wrap:wrap;gap:8px;align-items:end;margin-bottom:14px">
                <label style="display:flex;flex-direction:column;gap:3px;font-size:12px">
                  {gettext("Subscription")}
                  <select name="subscription_id" required>
                    <option :for={sub <- @subscriptions} value={sub.id}>{subscription_label(sub)}</option>
                  </select>
                  <span :if={@more_subscriptions} class="list-cut" style="color:var(--muted)">{gettext("The %{count} newest; there are more.", count: length(@subscriptions))}</span>
                </label>
                <label style="display:flex;flex-direction:column;gap:3px;font-size:12px">
                  {gettext("Feature")}
                  <select name="feature" required>
                    <option :for={feat <- Reads.feature_keys()} value={to_string(feat)}>{humanize_feature(feat)}</option>
                  </select>
                </label>
                <label style="display:flex;flex-direction:column;gap:3px;font-size:12px">
                  {gettext("Expires")}
                  <input type="date" name="expires_at" />
                </label>
                <.button variant="primary" type="submit" id="grant-entitlement">{gettext("Grant")}</.button>
              </form>

              <div id="entitlements-list">
                <div style="font-size:12px;font-weight:600;margin-bottom:6px">{gettext("Granted entitlements")}</div>
                <p :if={@entitlements == []} style="font-size:12px;color:var(--muted)">{gettext("None granted yet.")}</p>
                <p :if={@more_entitlements} class="list-cut" style="font-size:12px;color:var(--muted)">{gettext("The %{count} newest are listed; there are more.", count: length(@entitlements))}</p>
                <div :for={ent <- @entitlements} class="entitlement-row" style="display:flex;align-items:center;gap:8px;padding:4px 0;font-size:12px">
                  <span style="font-weight:600">{humanize_feature(ent.feature)}</span>
                  <span style="color:var(--muted)">· {entitlement_label(ent)}</span>
                  <.button phx-click="revoke_ent" phx-value-subscription_id={ent.subscription_id} phx-value-feature={to_string(ent.feature)} class="revoke-ent">{gettext("Revoke")}</.button>
                </div>
              </div>
            <% end %>
            <% end %>
          </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # `assigns` in a ~H block is the assigns map; the render helpers below need the page
  # items to resolve the plan being edited. A tiny shim keeps `find_plan/2` reusable
  # from both handle_event (socket) and render (assigns).
  defp assigns_socket(assigns), do: %{assigns: assigns}

  # -- helpers -----------------------------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Billing"), leaf]

  defp primary_price(none) when none in [[], :unavailable], do: "—"
  defp primary_price([price | _]), do: dollars(price.unit_amount)

  defp interval_label(:monthly), do: gettext("monthly")
  defp interval_label(:annual), do: gettext("annual")
  defp interval_label(:weekly), do: gettext("weekly")
  defp interval_label(:daily), do: gettext("daily")
  defp interval_label(:one_time), do: gettext("one-time")
  defp interval_label(other), do: Samen.UI.Names.name(other)

  defp subscription_label(sub) do
    plan = Map.get(sub, :__plan__)
    plan_name = (plan && (plan.label || plan.name)) || gettext("plan")
    "#{plan_name} · #{String.slice(sub.id, 0, 8)}"
  end

  defp entitlement_label(%{__subscription__: nil, subscription_id: id}), do: String.slice(id || "", 0, 8)
  defp entitlement_label(%{__subscription__: sub}), do: subscription_label(sub)

  defp plan_features(%{features: features}) when is_map(features) and map_size(features) > 0 do
    features |> Map.keys() |> Enum.map(&humanize_feature/1) |> Enum.sort()
  end

  defp plan_features(_), do: ["basic"]

  defp humanize_feature(key), do: Samen.UI.Names.lower(key)

  defp plan_bg("starter"), do: "#F0FDF4"
  defp plan_bg("growth"), do: "#EFF6FF"
  defp plan_bg("scale"), do: "#F5F3FF"
  defp plan_bg(_), do: "#F3F4F6"

  defp plan_fg("starter"), do: "#16A34A"
  defp plan_fg("growth"), do: "#2563EB"
  defp plan_fg("scale"), do: "#7C3AED"
  defp plan_fg(_), do: "#6B7280"

  # ADR-036 §4.5(3): unit_amount is the Money composite now — a plain integer
  # cents count is no longer the sole call shape (dollars(price.unit_amount)).
  defp dollars(%Money{} = money), do: Samen.Format.cents(money)
  defp dollars(cents) when is_integer(cents),
    do: Samen.Format.cents(cents)

  defp dollars(_), do: Samen.Format.cents(0)
end
