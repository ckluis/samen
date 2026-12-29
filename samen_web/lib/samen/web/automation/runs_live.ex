defmodule Samen.Web.Automation.RunsLive do
  @moduledoc false
  # The runs of the organisation's workflows - `/automation/runs` (ADR-061 §6), newest first, one bounded page at a time; with
  # `?workflow=<id>` those of one workflow. Every active member reads it. A run whose workflow the person cannot read is not listed
  # (`Samen.Web.Automation.RunReads`).
  #
  # For one workflow an admin can cancel all its open runs and let its held runs go on. Both ask `Samen.Automation.Runs` with the
  # person's own scope, which judges them again; a page on the operator plane changes nothing.
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Automation.Live, only: [assign_mount: 2, automation_sidebar: 1, run_path: 3, run_state: 1, runs_path: 2, said: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.Automation.Runs
  alias Samen.UI.Value
  alias Samen.Web.Automation.{Reads, RunReads, RunText}
  alias Samen.Web.{CurrentOrg, LoadOnce, TenantActor}
  require TenantActor

  use Samen.Web.ListLive,
    resource: Run,
    reads: &Samen.Web.Automation.RunReads.runs_page/3,
    sortable: [:inserted_at],
    default_sort: {:inserted_at, :desc},
    page_size: 25
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id, workflow_id: workflow_id(params)) |> LoadOnce.mounted(session, {org_id, workflow_id(params)}, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri), workflow_id: workflow_id(params), said: nil) |> LoadOnce.params({org_id, workflow_id(params)}, &load(&1, org_id))}
  end

  defp workflow_id(%{"workflow" => id}) when is_binary(id) and id != "", do: id
  defp workflow_id(_params), do: nil

  @doc false
  def load(socket, nil) do
    socket
    |> empty()
    |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, acting_scope: nil, actor_state: :ok, can_admin: false)
  end

  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> socket |> empty() |> assign(no_org: false, org_id: org_id) |> list()
      {:refused, socket} -> load_refused(socket, org_id)
    end
  end

  defp list(%{assigns: %{samen_mount: mount, acting_scope: scope, workflow_id: id}} = socket) do
    if RunReads.configured?(mount) do
      workflow = id && Reads.get_workflow_result(mount, scope, id)
      socket |> assign(workflow: workflow) |> init_list(RunReads.of_workflow(mount, id), scope)
    else
      assign(socket, configured?: false)
    end
  end

  @doc false
  def actor_regained(%{assigns: %{org_id: org_id}} = socket), do: load(socket, org_id)

  @doc false
  def actor_lost(%{assigns: %{org_id: org_id}} = socket), do: load_refused(socket, org_id)

  @doc false
  def actor_changed(socket), do: assign(socket, said: nil)

  defp load_refused(socket, org_id), do: socket |> Samen.Web.ListLive.refuse() |> empty() |> assign(no_org: false, org_id: org_id, said: nil)

  defp empty(socket) do
    socket
    |> assign_new(:return_to, fn -> nil end)
    |> assign_new(:workflow_id, fn -> nil end)
    |> assign_new(:said, fn -> nil end)
    |> assign(configured?: true, workflow: nil, page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
  end

  # -- events ------------------------------------------------------------------------------------------------------

  @impl true
  TenantActor.refuse_events()

  def handle_event(event, _params, %{assigns: %{workflow: {:ok, workflow}}} = socket) when event in ["cancel_all", "release"] do
    %{samen_mount: mount, org_id: org_id, acting_scope: acting} = socket.assigns

    said =
      if TenantActor.admin?(socket) do
        scope = TenantActor.write_scope(mount, org_id, acting)
        if event == "cancel_all", do: cancelled(Runs.cancel_all(scope, workflow.id, opts(mount))), else: released(Runs.release(scope, workflow.id, opts(mount)))
      else
        {:error, RunText.run_refusal(:forbidden)}
      end

    {:noreply, socket |> load(org_id) |> assign(said: said)}
  end

  def handle_event(event, _params, socket) when event in ["cancel_all", "release"], do: {:noreply, assign(socket, said: {:error, RunText.run_refusal(:not_found)})}

  defp cancelled({:ok, 0}), do: {:ok, gettext("No run was open.")}
  defp cancelled({:ok, count}), do: {:ok, ngettext("%{count} run was cancelled.", "%{count} runs were cancelled.", count)}
  defp cancelled({:error, reason}), do: {:error, RunText.run_refusal(reason)}

  defp released({:ok, 0}), do: {:ok, gettext("No run was held.")}
  defp released({:ok, count}), do: {:ok, ngettext("%{count} held run goes on.", "%{count} held runs go on.", count)}
  defp released({:error, reason}), do: {:error, RunText.run_refusal(reason)}

  @doc false
  # What the engine needs to act on this mount's rows.
  def opts(mount) do
    [
      workflow_module: Samen.Web.Mount.resource(mount, Workflow),
      run_module: Samen.Web.Mount.resource(mount, Run),
      transition_module: Samen.Web.Mount.resource(mount, Transition),
      repo: mount.repo
    ]
  end

  # -- render ------------------------------------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="automation-runs">
      <.app_shell>
        <:sidebar>
          <.automation_sidebar mount={@samen_mount} org_id={@org_id} active={:automation_runs} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Runs")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Automation"), gettext("Runs")]}>
          <:actions>
            <.button :if={@can_admin and match?({:ok, _}, @workflow)} type="button" phx-click="release" id="release-runs" busy_text={gettext("Releasing…")}>
              {gettext("Let held runs go on")}
            </.button>
            <.button
              :if={@can_admin and match?({:ok, _}, @workflow)}
              type="button"
              phx-click="cancel_all"
              id="cancel-runs"
              busy_text={gettext("Cancelling…")}
              confirm={gettext("Cancel every open run of this workflow? What they did already stays done.")}
            >
              {gettext("Cancel all open runs")}
            </.button>
          </:actions>
        </.topbar>

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Runs")} nothing={gettext("there are no runs to show")} />
        <% not @configured? -> %>
          <div class="wrap"><.empty_state title={gettext("This app keeps no log of runs.")} body={gettext("Its workflows run without one.")} /></div>
        <% true -> %>
          <.said said={@said} />

          <div class="wrap">
            <div class="gtitle">
              <h3>{heading(@workflow)}</h3>
              <a :if={@workflow_id} href={runs_path(@samen_mount, @org_id)} class="lane">{gettext("Show the runs of all workflows")}</a>
            </div>
            <.list_view
              id="runs-list"
              page={@page}
              state={@list_state}
              error={@list_error}
              retry_event="list_retry"
              row_class="run-row"
              filter_placeholder={gettext("Workflow or state…")}
              empty_text={gettext("No runs yet.")}
              empty_icon="⚙"
              empty_body={gettext("A run appears here when a workflow starts.")}
            >
              <:head>
                <th scope="col">{gettext("Workflow")}</th>
                <th scope="col">{gettext("State")}</th>
                <th scope="col">{gettext("Step")}</th>
                <.sort_header field={:inserted_at} label={gettext("Started")} sort={@list_state.sort} />
              </:head>
              <:row :let={row}>
                <td class="run-workflow"><a href={run_path(@samen_mount, @org_id, row.id)} style="font-weight:600">{row.workflow.name}</a></td>
                <td class="run-state"><.run_state run={row.run} /></td>
                <td class="run-step">{if row.run.current_step, do: RunText.step(RunReads.steps(row.run), row.run.current_step), else: "—"}</td>
                <td class="run-started">{Value.show(row.run.inserted_at)}</td>
              </:row>
            </.list_view>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp heading({:ok, workflow}), do: workflow.name
  defp heading({:error, _reason}), do: gettext("This workflow is not there")
  defp heading(nil), do: gettext("All runs")
end
