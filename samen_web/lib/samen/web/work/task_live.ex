defmodule Samen.Web.Work.TaskLive do
  @moduledoc false
  # Framework Work / Task Detail — task metadata + its direct Subtask children,
  # host-agnostic (ADR-009), mirroring `Samen.Web.Support.TicketLive`'s shape but
  # simpler (no PII, no conversation thread).
  #
  # A task has no protected field of its own. "More fields" shows the fields the operator of the app added (`Samen.Web.OperatorFields`),
  # resolved on the acting plane by the read.
  #
  # ## A3 write side
  #
  # The status select's submitted value is matched against the BOUNDED enum in
  # `Reads.update_task_status/4` (client input never mints an atom; garbage is
  # refused). Write affordances are offered on the tenant plane only.
  #
  # "Edit" changes the task, "New subtask" makes one under it: one window, whose `form_mode` says which (`Samen.Web.Work.TaskForm`).
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Work.Live, only: [assign_mount: 2, work_sidebar: 1, work_path: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.{CurrentOrg, LoadOnce, Mount, OperatorFields}
  alias Samen.Web.Reads.Guard
  alias Samen.Web.Work.{People, Reads, TaskForm}
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    task_id = Map.get(params, "id")

    {:ok, socket |> assign(org_id: org_id, task_id: task_id, return_to: nil) |> LoadOnce.mounted(session, {org_id, task_id}, &load(&1, org_id, task_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    task_id = Map.get(params, "id") || socket.assigns.task_id
    {:noreply, socket |> assign(org_id: org_id, task_id: task_id, return_to: return_path(uri)) |> LoadOnce.params({org_id, task_id}, &load(&1, org_id, task_id))}
  end

  @doc false
  def load(socket, nil, _task_id) do
    socket
    |> assign(form: nil, form_mode: nil, people: {:ok, []}, person: {:ok, nil})
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      task: nil,
      subtasks: [],
      load_error: nil,
      subtasks_failed: false
    )
    |> assign(acting_scope: nil, actor_state: :ok, can_write: false)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read, nothing
  # can be written, and the page is re-resolved on every `handle_params`.
  def load(socket, org_id, task_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, task_id, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, socket.assigns[:task_id])

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id)

  defp load_refused(socket, org_id) do
    socket
    |> assign(form: nil, form_mode: nil, people: {:ok, []}, person: {:ok, nil})
    |> assign(
      no_org: false,
      org_id: org_id,
      task: nil,
      subtasks: [],
      load_error: nil,
      subtasks_failed: false,
      status_error: nil
    )
  end

  defp load_for(socket, task_id, scope) do
    mount = socket.assigns.samen_mount
    socket = assign(socket, form: nil, form_mode: nil, people: {:ok, []}, person: {:ok, nil})

    # A FAILED read is the error state (retry), never "Task not found."; the subtasks read
    # fails on its own and blanks only its own list.
    case Reads.get_task_result(mount, scope, task_id) do
      {:ok, task} ->
        subtasks = Reads.subtasks_result(mount, scope, task.id)

        assign(socket,
          no_org: false,
          task: task,
          person: People.shown(mount, scope, task.owner_id),
          load_error: nil,
          subtasks: Samen.Web.Reads.Guard.value(subtasks, []),
          subtasks_failed: Samen.Web.Reads.Guard.unavailable?(subtasks),
          status_error: nil
        )

      {:error, :not_found} ->
        assign(socket, no_org: false, task: nil, subtasks: [], load_error: nil, subtasks_failed: false, status_error: nil)

      {:error, :unavailable} ->
        assign(socket,
          no_org: false,
          task: nil,
          subtasks: [],
          load_error: Samen.Web.Reads.Guard.message(),
          subtasks_failed: false,
          status_error: nil
        )
    end
  end

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.task_id)}

  def handle_event("update_status", %{"status" => status}, socket) do
    %{samen_mount: mount, org_id: org_id, task_id: task_id, acting_scope: scope} = socket.assigns

    case Reads.update_task_status(mount, scope, task_id, status) do
      {:ok, _task} -> {:noreply, load(socket, org_id, task_id)}
      {:error, _reason} -> {:noreply, assign(socket, status_error: gettext("Could not update status."))}
    end
  end

  # A form needs the task it is about, and a role that may write.
  def handle_event(event, _params, %{assigns: assigns} = socket)
      when event in ["edit_task", "new_subtask", "validate_form", "save_form"] and (is_nil(assigns.task) or not assigns.can_write),
      do: {:noreply, socket}

  def handle_event("edit_task", _params, socket), do: {:noreply, open_form(socket, :edit)}
  def handle_event("new_subtask", _params, socket), do: {:noreply, open_form(socket, :subtask)}
  def handle_event("cancel_form", _params, socket), do: {:noreply, assign(socket, form: nil, form_mode: nil)}

  def handle_event(event, _params, %{assigns: %{form: nil}} = socket) when event in ["validate_form", "save_form"], do: {:noreply, socket}

  def handle_event("validate_form", %{"form" => params}, socket),
    do: {:noreply, assign(socket, form: AshPhoenix.Form.validate(socket.assigns.form, form_params(params, socket)))}

  def handle_event("save_form", %{"form" => params}, socket) do
    case Guard.submit_form(:work_save_task, socket.assigns.org_id, socket.assigns.form, form_params(params, socket)) do
      {:ok, _task} -> {:noreply, load(socket, socket.assigns.org_id, socket.assigns.task_id)}
      {:error, kind} when is_atom(kind) -> {:noreply, put_flash(socket, :error, Guard.write_copy(kind, gettext("save that task")))}
      {:error, form} -> {:noreply, assign(socket, form: form)}
    end
  end

  # The person's role or id changed while the page was open: a form holds the scope it was built with, so it is built again.
  @doc false
  def actor_changed(%{assigns: %{form_mode: mode, task: task}} = socket) when mode != nil and task != nil, do: open_form(socket, mode)
  def actor_changed(socket), do: socket

  defp open_form(socket, mode) do
    %{samen_mount: mount, acting_scope: scope, task: task} = socket.assigns
    form = if mode == :edit, do: TaskForm.update(task, scope), else: TaskForm.create(mount, scope)
    assign(socket, form: form, form_mode: mode, people: People.options(mount, scope))
  end

  # Where a subtask belongs is the page's to say, not the form's.
  defp form_params(params, %{assigns: %{form_mode: :subtask} = assigns}),
    do: assigns.samen_mount |> TaskForm.params(params) |> Map.merge(%{"org_id" => assigns.org_id, "parent_id" => assigns.task.id})

  defp form_params(params, %{assigns: assigns}), do: assigns.samen_mount |> TaskForm.params(params) |> Map.drop(["org_id", "parent_id"])

  @impl true
  def render(assigns) do
    ~H"""
    <div id="work-task">
      <.app_shell>
        <:sidebar>
          <.work_sidebar mount={@samen_mount} org_id={@org_id} active={:work_tasks} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Task")} crumbs={crumbs(@samen_mount, @org_id, @task)}>
          <:actions>
            <.button href={"#{work_path(@samen_mount)}?org=#{@org_id}"}>{gettext("← Back to tasks")}</.button>
            <.button :if={@can_write and @task != nil} id="edit-task" phx-click="edit_task">{gettext("Edit")}</.button>
            <.button :if={@can_write and @task != nil} id="new-subtask" phx-click="new_subtask">{gettext("New subtask")}</.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
          <% @no_org -> %>
            <.no_org_card mount={@samen_mount} />
          <% @actor_state in [:denied, :unavailable] -> %>
            <.actor_refused state={@actor_state} title={gettext("Task")} nothing={gettext("there is no task to show")} />
          <% is_nil(@task) and @load_error != nil -> %>
            <div class="wrap">
              <.error_state class="task-error" body={@load_error} retry_event="retry_load" />
            </div>
          <% is_nil(@task) -> %>
            <div class="wrap">
              <div class="card" id="task-not-found" style="padding:20px">{gettext("Task not found.")}</div>
            </div>
          <% true -> %>
            <div class="wrap">
              <div class="card" id="task-detail" style="padding:20px">
                <h2 style="margin-top:0">{@task.title || "(untitled)"}</h2>
                <p :if={@task.body} id="task-body" style="color:var(--muted);white-space:pre-wrap;overflow-wrap:anywhere">{@task.body}</p>

                <div :if={@status_error} class="form-error" style="color:var(--bad,#b91c1c);font-size:12px;margin-bottom:8px">
                  {@status_error}
                </div>

                <div class="meta" style="display:flex;gap:16px;flex-wrap:wrap;margin-bottom:16px">
                  <div>
                    <span style="font-size:11px;color:var(--muted);display:block">{gettext("Kind")}</span>
                    <.pill variant="mut">{Samen.UI.Names.name(@task.kind)}</.pill>
                  </div>
                  <div>
                    <span style="font-size:11px;color:var(--muted);display:block">{gettext("Status")}</span>
                    <%= if @can_write do %>
                      <form phx-change="update_status" id="status-form">
                        <select name="status">
                          <option :for={s <- Reads.task_statuses()} value={s} selected={s == @task.status}>
                            {s}
                          </option>
                        </select>
                      </form>
                    <% else %>
                      <.pill variant="info">{Samen.UI.Names.name(@task.status)}</.pill>
                    <% end %>
                  </div>
                  <div>
                    <span style="font-size:11px;color:var(--muted);display:block">{gettext("Priority")}</span>
                    <.pill variant="info">{Samen.UI.Names.name(@task.priority)}</.pill>
                  </div>
                  <div :if={@task.owner_id} id="task-person">
                    <span style="font-size:11px;color:var(--muted);display:block">{gettext("Person")}</span>
                    {person(@person)}
                  </div>
                  <div :if={@task.due_at}>
                    <span style="font-size:11px;color:var(--muted);display:block">{gettext("Due")}</span>
                    {Samen.UI.Value.show(@task.due_at)}
                  </div>
                </div>

                <OperatorFields.more_fields resource={Mount.resource(@samen_mount, Task)} record={@task} />

                <h3 id="subtasks-heading" style="font-size:14px;margin-bottom:8px">
                  {gettext("Subtasks")} <span class="n">{length(@subtasks)}</span>
                </h3>
                <.error_state :if={@subtasks_failed} class="subtasks-error" body={Samen.Web.Reads.Guard.message()} retry_event="retry_load" />
                <ul :if={@subtasks != []} id="subtasks-list" style="list-style:none;padding:0;margin:0">
                  <li :for={sub <- @subtasks} class="subtask-row" style="padding:8px 0;border-top:1px solid var(--line,#eee)">
                    <a href={"#{work_path(@samen_mount)}/tasks/#{sub.id}?org=#{@org_id}"} style="text-decoration:none;color:#3a3b45;font-weight:500">
                      {sub.title || "(untitled)"}
                    </a>
                    <.pill variant={if sub.status == :completed, do: "ok", else: "mut"}>{Samen.UI.Names.name(sub.status)}</.pill>
                  </li>
                </ul>
                <.list_cut shown={@subtasks} />
                <p :if={@subtasks == [] and not @subtasks_failed} id="subtasks-empty" style="color:var(--muted);font-size:13px">{gettext("No subtasks.")}</p>
              </div>
            </div>

            <.modal :if={@form != nil and @can_write} id="task-modal" title={if(@form_mode == :edit, do: gettext("Edit task"), else: gettext("New subtask"))} on_cancel="cancel_form">
              <.simple_form :let={f} for={@form} id="task-form" phx-change="validate_form" phx-submit="save_form">
                <TaskForm.fields form={f} mount={@samen_mount} people={@people} />
                <:actions>
                  <.button variant="primary" type="submit">{gettext("Save task")}</.button>
                  <.button type="button" phx-click="cancel_form">{gettext("Cancel")}</.button>
                </:actions>
              </.simple_form>
            </.modal>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp person({:ok, nil}), do: gettext("Somebody who cannot be named here")
  defp person({:ok, name}), do: name
  defp person({:error, _}), do: gettext("The name could not be read right now.")

  defp crumbs(_mount, _org_id, nil), do: [gettext("Work"), gettext("Task")]
  defp crumbs(mount, org_id, task), do: [CurrentOrg.name(mount, org_id), gettext("Work"), task.title || gettext("Task")]
end
