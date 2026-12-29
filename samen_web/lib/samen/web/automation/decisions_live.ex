defmodule Samen.Web.Automation.DecisionsLive do
  @moduledoc false
  # "My decisions" - `/automation/decisions` (ADR-061 §6): the runs that wait for a decision the signed-in person can take, the
  # longest waiting first. Each links to the page of its run, which shows the record and has the buttons, so nobody decides
  # without seeing what about. What is listed follows the role the person holds now (`Samen.Web.TenantActor`); whether they may
  # decide is judged again at the click.
  use Phoenix.LiveView

  import Samen.UI
  import Samen.Web.Automation.Live, only: [assign_mount: 2, automation_sidebar: 1, run_path: 3]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  alias Samen.UI.Value
  alias Samen.Web.Automation.{RunReads, RunText}
  alias Samen.Web.{CurrentOrg, LoadOnce, TenantActor}
  require TenantActor

  use Samen.Web.ListLive,
    resource: Run,
    reads: &Samen.Web.Automation.RunReads.decisions_page/3,
    sortable: [:inserted_at],
    default_sort: {:inserted_at, :asc},
    page_size: 25
  use Gettext, backend: Samen.Web.Gettext

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    {:ok, socket |> assign(org_id: org_id) |> LoadOnce.mounted(session, org_id, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    {:noreply, socket |> assign(org_id: org_id, return_to: return_path(uri)) |> LoadOnce.params(org_id, &load(&1, org_id))}
  end

  @doc false
  def load(socket, nil) do
    socket |> empty() |> assign(no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil), org_id: nil, acting_scope: nil, actor_state: :ok)
  end

  def load(socket, org_id) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, %{assigns: %{samen_mount: mount, acting_scope: scope}} = socket} ->
        socket = socket |> empty() |> assign(no_org: false, org_id: org_id)
        if RunReads.configured?(mount), do: init_list(socket, mount, scope), else: assign(socket, configured?: false)

      {:refused, socket} ->
        load_refused(socket, org_id)
    end
  end

  @doc false
  def actor_regained(%{assigns: %{org_id: org_id}} = socket), do: load(socket, org_id)

  @doc false
  def actor_lost(%{assigns: %{org_id: org_id}} = socket), do: load_refused(socket, org_id)

  @doc false
  # What a person can decide follows their role, so a list made for the old one is read again.
  def actor_changed(%{assigns: %{samen_mount: mount, acting_scope: scope}} = socket), do: init_list(socket, mount, scope)

  defp load_refused(socket, org_id), do: socket |> Samen.Web.ListLive.refuse() |> empty() |> assign(no_org: false, org_id: org_id)

  defp empty(socket) do
    socket
    |> assign_new(:return_to, fn -> nil end)
    |> assign(configured?: true, page: %Samen.Web.Page{}, list_state: %Samen.Web.ListState{}, list_error: nil)
  end

  @impl true
  TenantActor.refuse_events()
  # The page has no event of its own: those of the list are answered before this.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="automation-decisions">
      <.app_shell>
        <:sidebar>
          <.automation_sidebar mount={@samen_mount} org_id={@org_id} active={:automation_decisions} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("My decisions")} crumbs={[CurrentOrg.name(@samen_mount, @org_id), gettext("Automation"), gettext("My decisions")]} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("My decisions")} nothing={gettext("there are no decisions to show")} />
        <% not @configured? -> %>
          <div class="wrap"><.empty_state title={gettext("This app keeps no log of runs.")} body={gettext("No workflow can ask for a decision here.")} /></div>
        <% true -> %>
          <div class="wrap">
            <div class="gtitle"><h3>{gettext("Waiting for you")}</h3></div>
            <.list_view
              id="decisions-list"
              page={@page}
              state={@list_state}
              error={@list_error}
              retry_event="list_retry"
              row_class="decision-row"
              filter_placeholder={gettext("Workflow…")}
              empty_text={gettext("Nothing waits for you.")}
              empty_icon="✓"
              empty_body={gettext("A run appears here when a workflow needs a decision that you can take.")}
            >
              <:head>
                <th scope="col">{gettext("Decision")}</th>
                <th scope="col">{gettext("Workflow")}</th>
                <.sort_header field={:inserted_at} label={gettext("Started")} sort={@list_state.sort} />
                <th scope="col">{gettext("Time limit")}</th>
              </:head>
              <:row :let={row}>
                <td class="decision-step">
                  <a href={run_path(@samen_mount, @org_id, row.id)} style="font-weight:600">{RunText.step(RunReads.steps(row.run), row.run.current_step)}</a>
                </td>
                <td class="decision-workflow">{row.workflow.name}</td>
                <td class="decision-started">{Value.show(row.run.inserted_at)}</td>
                <td class="decision-limit">{if row.run.wake_at, do: Value.show(row.run.wake_at), else: gettext("None")}</td>
              </:row>
            </.list_view>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end
end
