defmodule Samen.Web.Work.TasksLive do
  @moduledoc false
  # Framework Work / Task Inbox — the inherited Work domain rendered as real UI,
  # host-agnostic (ADR-009), mirroring `Samen.Web.Support.TicketsLive`'s shape.
  #
  # No PII (INV-1) — `title` is freeform authored content, unvaulted, and never
  # resolved through `PiiResolution`. The list reads no field of the operator's own; the form for a new task has their inputs
  # (`Samen.Web.OperatorFields`).
  #
  # ## ListLive + sanctioned CRUD
  #
  # The inbox rides the A2 kit contract: `use Samen.Web.ListLive` + the BOUNDED
  # `Reads.tasks_page/3` buys sort/filter/keyset-pagination/empty-state as kit
  # defaults. The write side: "New task" opens a `modal/1` hosting an
  # `AshPhoenix.Form`-backed `simple_form/1` create; each row carries a
  # `delete_confirm/1` (=archive, ADR-040 §5.9 — never a hard delete via this
  # surface). Write affordances are offered on the tenant plane only.
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Work.Live, only: [assign_mount: 2, work_sidebar: 1, work_path: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Mount
  alias Samen.Web.OperatorFields
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Web.Work.Reads

  use Samen.Web.ListLive,
    resource: Task,
    reads: &Samen.Web.Work.Reads.tasks_page/3,
    sortable: [:title, :status, :priority, :due_at],
    filter_fields: [:title],
    default_sort: {:title, :asc}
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
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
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
    |> assign(new_form: new_task_form(mount, scope))
    |> init_list(mount, scope)
  end

  # -- A3 CRUD events (list events belong to the ListLive hook) -----------------

  @impl true
  TenantActor.refuse_events()

  def handle_event("new_task", _params, socket) do
    %{samen_mount: mount, acting_scope: scope} = socket.assigns
    {:noreply, assign(socket, show_new: true, new_form: new_task_form(mount, scope))}
  end

  def handle_event("cancel_new", _params, socket) do
    {:noreply, assign(socket, show_new: false)}
  end

  def handle_event("validate_new", %{"form" => params}, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new_form, with_org(params, socket))
    {:noreply, assign(socket, new_form: form)}
  end

  def handle_event("save_new", %{"form" => params}, socket) do
    case Guard.submit_form(:work_save_task, socket.assigns[:org_id], socket.assigns.new_form, with_org(params, socket)) do
      {:ok, _task} ->
        {:noreply, socket |> assign(show_new: false) |> load(socket.assigns.org_id)}

      {:error, kind} when is_atom(kind) ->
        {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that task")))}

      {:error, form} ->
        {:noreply, assign(socket, new_form: form)}
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    %{samen_mount: mount, org_id: org_id, acting_scope: scope} = socket.assigns

    case Reads.delete_task(mount, scope, id) do
      :ok ->
        {:noreply, load(assign(socket, delete_error: nil), org_id)}

      {:error, _reason} ->
        {:noreply, assign(socket, delete_error: gettext("Could not archive this task."))}
    end
  end

  # The person's role or id changed while the page was open (`Samen.Web.TenantActor.recheck_event/3`): a form built at
  # load holds the scope it was built with, so it is built again with the fresh one.
  @doc false
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket),
    do: assign(socket, new_form: new_task_form(mount, scope))

  defp new_task_form(mount, scope) do
    Mount.resource(mount, Task)
    |> AshPhoenix.Form.for_create(:create, scope: scope, context: Samen.OperatorFields.person_context())
    |> to_form()
  end

  defp with_org(params, socket) do
    socket.assigns.samen_mount |> Mount.resource(Task) |> OperatorFields.params(params) |> Map.put("org_id", socket.assigns.org_id)
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="work">
      <.app_shell>
        <:sidebar>
          <.work_sidebar mount={@samen_mount} org_id={@org_id} active={:work_tasks} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Work")} crumbs={crumbs(@samen_mount, @org_id, gettext("Tasks"))}>
          <:actions>
            <.button :if={@can_write and not @no_org} variant="primary" phx-click="new_task" id="new-task">
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M12 3v18M3 12h18" />
                </svg>
              </:icon>
              {gettext("New task")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Tasks")} nothing={gettext("there are no tasks to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Work org: %{org_id}", org_id: @org_id)}</span>

          <div :if={@delete_error} class="wrap" style="margin-bottom:0">
            <div class="card form-error" id="delete-error" style="padding:10px 14px;color:var(--bad, #b91c1c);font-size:12px">
              {@delete_error}
            </div>
          </div>

          <div class="wrap">
            <div id="tasks">
              <div class="gtitle">
                <h3>{gettext("Task Inbox")}</h3>
                <span class="n">{length(@page.items)}</span>
              </div>
              <.list_view
                id="tasks-list"
                page={@page}
                state={@list_state}
                row_class="task-row"
                filter_placeholder={gettext("Filter tasks…")}
                empty_text={gettext("No tasks yet.")}
                empty_icon="✓"
                empty_body={gettext("Tasks land here with status, priority, and due date.")}
              >
                <:empty_actions :if={@can_write}>
                  <.button variant="primary" phx-click="new_task" id="empty-new-task">{gettext("New task")}</.button>
                </:empty_actions>
                <:head>
                  <.sort_header field={:title} label={gettext("Title")} sort={@list_state.sort} width="34%" />
                  <.sort_header field={:status} label={gettext("Status")} sort={@list_state.sort} width="16%" />
                  <.sort_header field={:priority} label={gettext("Priority")} sort={@list_state.sort} width="16%" />
                  <.sort_header field={:due_at} label={gettext("Due")} sort={@list_state.sort} width="20%" />
                  <th :if={@can_write} scope="col" style="width:10%"><span class="sr-only">{gettext("Actions")}</span></th>
                </:head>
                <:row :let={task}>
                  <td class="wk-title">
                    <a href={"#{work_path(@samen_mount)}/tasks/#{task.id}?org=#{@org_id}"} style="font-weight:500;color:#3a3b45;text-decoration:none">
                      {task.title || "(untitled)"}
                    </a>
                  </td>
                  <td class="wk-status">
                    <.pill variant={status_variant(task.status)}>{status_label(task.status)}</.pill>
                  </td>
                  <td class="wk-priority">
                    <.pill variant={priority_variant(task.priority)}>{priority_label(task.priority)}</.pill>
                  </td>
                  <td class="wk-due" style="font-size:12px;color:var(--muted)">
                    {due_cell(task)}
                  </td>
                  <td :if={@can_write} class="wk-actions">
                    <.delete_confirm phx-click="delete" phx-value-id={task.id} />
                  </td>
                </:row>
              </.list_view>
            </div>
          </div>

          <.modal :if={@show_new and @new_form != nil and @can_write} id="new-task-modal" title={gettext("New task")} on_cancel="cancel_new">
            <.simple_form :let={f} for={@new_form} id="new-task-form" phx-change="validate_new" phx-submit="save_new">
              <.form_field field={f[:title]} label={gettext("Title")} />
              <.form_field
                field={f[:priority]}
                label={gettext("Priority")}
                type="select"
                options={[{gettext("low"), "low"}, {gettext("normal"), "normal"}, {gettext("high"), "high"}, {gettext("urgent"), "urgent"}]}
              />
              <OperatorFields.inputs resource={Mount.resource(@samen_mount, Task)} form={f} />
              <:actions>
                <.button variant="primary" type="submit">{gettext("Save task")}</.button>
                <.button type="button" phx-click="cancel_new">{gettext("Cancel")}</.button>
              </:actions>
            </.simple_form>
          </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  # -- helpers ------------------------------------------------------------------

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Work"), leaf]

  defp status_variant(:pending), do: "warn"
  defp status_variant(:in_progress), do: "info"
  defp status_variant(:completed), do: "ok"
  defp status_variant(:cancelled), do: "mut"
  defp status_variant(_), do: "mut"

  defp status_label(:pending), do: gettext("pending")
  defp status_label(:in_progress), do: gettext("in progress")
  defp status_label(:completed), do: gettext("completed")
  defp status_label(:cancelled), do: gettext("cancelled")
  defp status_label(other), do: Samen.UI.Names.name(other)

  defp priority_variant(:low), do: "mut"
  defp priority_variant(:normal), do: "info"
  defp priority_variant(:high), do: "warn"
  defp priority_variant(:urgent), do: "bad"
  defp priority_variant(_), do: "mut"

  defp priority_label(:low), do: gettext("low")
  defp priority_label(:normal), do: gettext("normal")
  defp priority_label(:high), do: gettext("high")
  defp priority_label(:urgent), do: gettext("urgent")
  defp priority_label(other), do: Samen.UI.Names.name(other)

  defp due_cell(%{due_at: %DateTime{} = dt, status: status}) when status not in [:completed, :cancelled] do
    case DateTime.diff(dt, DateTime.utc_now(), :second) do
      secs when secs < 0 -> Samen.UI.Value.pill("bad", gettext("overdue"))
      secs when secs < 86_400 -> gettext("%{count}h left", count: div(secs, 3600))
      secs -> gettext("%{count}d left", count: div(secs, 86_400))
    end
  end

  defp due_cell(_), do: "—"
end
