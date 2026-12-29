defmodule Samen.Web.Automation.BuilderLive do
  @moduledoc false
  # The workflows of an organisation - `/automation` (ADR-039 §12, ADR-061 §6), mounted by `Samen.Web.Router.samen_automation_routes/2` over the
  # host's `Workflow`, on the tenant plane only. Every active member reads the list. An admin makes and edits a workflow on the page
  # of `Samen.Web.Automation.EditorLive`, and here pauses, activates, runs or starts again one of them.
  #
  #   * **Pause and resume** write the tenant's `status` through the ordinary `:update` (`Reads.toggle_pause/3`). A workflow the operator
  #     stopped is not started again here.
  #   * **Run now** starts the workflow by hand through `Samen.Automation.trigger_manual/2`, the same way an event or a schedule does.
  #
  # Each handler asks for the role itself, and the kernel judges every write again. The list is server-rendered HTML; the buttons need
  # the socket (ADR-042 Class B).
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Automation.Live, only: [assign_mount: 2, automation_sidebar: 1, editor_path: 3]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.Automation.Reads
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  use Samen.Web.ListLive,
    resource: Workflow,
    reads: &Samen.Web.Automation.Reads.workflows_page/3,
    sortable: [:name, :status, :trigger_kind],
    filter_fields: [:name],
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
    |> ensure_defaults()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil)
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false, can_admin: false)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  # WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never `Mount.scope/2`'s fixed
  # `:member`. A denial or a failed lookup is a STATE of the page: nothing is listed, nothing can be written. Reading the
  # workflows is open to every active member; every write (pause, start again, run) is an admin's, and each handler checks it itself.
  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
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
    |> Samen.Web.ListLive.refuse()
    |> ensure_defaults()
    |> assign(no_org: false, org_id: org_id)
    |> assign(page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{})
  end

  defp load_for(socket, org_id, scope) do
    mount = socket.assigns.samen_mount

    socket
    |> ensure_defaults()
    |> assign(no_org: false, org_id: org_id)
    |> init_list(mount, scope)
  end

  defp ensure_defaults(socket) do
    socket
    |> assign_new(:return_to, fn -> nil end)
    |> assign_new(:wf_error, fn -> nil end)
    |> assign_new(:run_error, fn -> nil end)
    |> assign_new(:run_ok, fn -> nil end)
  end

  # -- events (list events belong to the ListLive hook) ---------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("toggle_pause", %{"id" => id}, socket) do
    {:noreply, mutate(socket, &Reads.toggle_pause(&1, &2, id))}
  end

  def handle_event("rearm", %{"id" => id}, socket) do
    {:noreply, mutate(socket, &Reads.rearm(&1, &2, id))}
  end

  def handle_event("run_now", %{"id" => id}, socket) do
    if TenantActor.admin?(socket), do: run_now(socket, id), else: {:noreply, assign(socket, run_error: refusal(socket.assigns.samen_mount), run_ok: nil)}
  end

  # -- write plumbing --------------------------------------------------------------

  defp run_now(socket, id) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Reads.get_workflow_result(mount, scope, id) do
      {:error, :not_found} ->
        {:noreply, assign(socket, run_error: gettext("Workflow not found."), run_ok: nil)}

      {:error, :unavailable} ->
        {:noreply, assign(socket, run_error: gettext("We couldn't load this workflow right now. Nothing was run — try again."), run_ok: nil)}

      {:ok, wf} ->
        case Reads.run_now(mount, org_id, wf) do
          {:ok, %{enqueued: true} = result} ->
            {:noreply, assign(socket, run_ok: gettext("Run enqueued (event %{event_id}).", event_id: result.event_id), run_error: nil)}

          {:error, reason} ->
            {:noreply, assign(socket, run_error: run_error_copy(reason), run_ok: nil)}
        end
    end
  end

  # A guarded write: the page checks the person's own role (an admin's: `TenantActor.admin?/1`, false on the operator plane),
  # then the kernel-enforced Ash action runs with the acting person's own scope (`TenantActor.write_scope/3`).
  defp mutate(socket, fun) do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    if TenantActor.admin?(socket) and org_id != nil do
      case fun.(mount, TenantActor.write_scope(mount, org_id, acting)) do
        {:ok, _workflow} -> socket |> assign(wf_error: nil) |> load(org_id)
        {:error, message} -> assign(socket, wf_error: message)
      end
    else
      assign(socket, wf_error: refusal(mount))
    end
  end

  defp refusal(%Samen.Web.Mount{plane: %{kind: :operator}}), do: gettext("Read-only on this plane.")
  defp refusal(_mount), do: gettext("Changing automations needs an admin role.")

  defp run_error_copy(:no_automation_module), do: gettext("Automation is not configured on this host.")
  defp run_error_copy(:draft), do: gettext("This workflow is a draft. Activate it first; nothing was run.")
  defp run_error_copy(:paused), do: gettext("This workflow is paused. Resume it first; nothing was run.")
  defp run_error_copy(:operator_stopped), do: gettext("The operator has stopped this workflow. Nothing was run.")
  defp run_error_copy(_other), do: gettext("That run could not be enqueued.")

  # -- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="automation-builder">
      <.app_shell>
        <:sidebar>
          <.automation_sidebar mount={@samen_mount} org_id={@org_id} active={:automation} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Automation")} crumbs={crumbs(@samen_mount, @org_id)}>
          <:actions>
            <a :if={@can_admin} href={editor_path(@samen_mount, @org_id, nil)} class="btn primary" id="new-workflow-btn" style="text-decoration:none">{gettext("New workflow")}</a>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Automation")} nothing={gettext("there are no workflows to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Automation org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@wf_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="wf-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@wf_error}
            </div>
          </div>

          <div :if={@run_ok} class="wrap" style="margin-bottom:0">
            <div class="card" id="run-ok" style="padding:10px 14px;color:#0a7a3d;font-size:12px">{@run_ok}</div>
          </div>

          <div :if={@run_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="run-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@run_error}
            </div>
          </div>

          <div class="wrap">
            <div id="workflows">
              <div class="gtitle">
                <h3>{gettext("Workflows")}</h3>
                <span class="n">{length(@page.items)}</span>
                <span class="lane">{gettext("· what starts them, and the steps they take")}</span>
              </div>
              <.list_view
                id="workflows-list"
                page={@page}
                state={@list_state}
                row_class="workflow-row"
                filter_placeholder={gettext("Filter workflows…")}
                empty_text={gettext("No workflows yet.")}
                empty_icon="⚙"
                empty_body={gettext("Make a workflow: say what starts it, and what happens then, step by step.")}
              >
                <:head>
                  <.sort_header field={:name} label={gettext("Workflow")} sort={@list_state.sort} width="22%" />
                  <.sort_header field={:trigger_kind} label={gettext("Trigger")} sort={@list_state.sort} width="12%" />
                  <th scope="col" style="width:24%">{gettext("Resource")}</th>
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="10%" />
                  <th scope="col" style="width:8%">{gettext("Conditions")}</th>
                  <th scope="col" style="width:8%">{gettext("Steps")}</th>
                  <th :if={@can_admin} scope="col" style="width:24%">
                    <span class="sr-only">{gettext("Actions")}</span>
                  </th>
                </:head>
                <:row :let={wf}>
                  <td class="wf-name">
                    <div style="font-weight:600;color:#3a3b45">{wf.name}</div>
                  </td>
                  <td class="wf-trigger"><.pill variant="info">{Samen.UI.Names.name(wf.trigger_kind)}</.pill></td>
                  <td class="wf-resource" style="color:var(--muted);font-size:11px">{wf.resource_key || "—"}</td>
                  <td class="wf-status">
                    <span class={"pill pill-#{wf.status}"}>{Samen.UI.Names.name(wf.status)}</span>
                    <span :if={wf.disabled_by_operator_at} class="pill pill-killed" id={"op-killed-#{wf.id}"}>
                      {if wf.disabled_reason == :rate_tripped, do: gettext("stopped: too many runs"), else: "operator-killed"}
                    </span>
                  </td>
                  <td class="wf-conditions-count">{length(wf.conditions || [])}</td>
                  <td class="wf-steps-count">{steps_count(wf)}</td>
                  <td :if={@can_admin} class="wf-row-actions">
                    <div style="display:flex;gap:6px;align-items:center;white-space:nowrap">
                      <a href={editor_path(@samen_mount, @org_id, wf.id)} class="btn" id={"edit-#{wf.id}"} style="text-decoration:none" aria-label={gettext("Edit %{name}", name: wf.name)}>{gettext("Edit")}</a>
                      <.button phx-click="toggle_pause" phx-value-id={wf.id} id={"pause-#{wf.id}"}>
                        {switch_label(wf.status)}
                      </.button>
                      <.button
                        :if={wf.disabled_reason == :rate_tripped}
                        phx-click="rearm"
                        phx-value-id={wf.id}
                        id={"rearm-#{wf.id}"}
                      >
                        {gettext("Start again")}
                      </.button>
                      <.button phx-click="run_now" phx-value-id={wf.id} id={"run-now-#{wf.id}"}>{gettext("Run now")}</.button>
                    </div>
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id), do: [CurrentOrg.name(mount, org_id), gettext("Settings"), gettext("Automation")]

  defp switch_label(:draft), do: gettext("Activate")
  defp switch_label(:paused), do: gettext("Resume")
  defp switch_label(_active), do: gettext("Pause")

  defp steps_count(%{steps: steps}) when is_list(steps), do: length(steps)
  defp steps_count(_no_steps), do: "—"
end
