defmodule Samen.Web.Work.TaskTreeLive do
  @moduledoc false
  # Framework Work / Tree page — Tasks rendered as a hierarchical parent/child TREE over the
  # self-referential `Task.:parent_id`, the G6 TREE view and the FIRST client of the generic
  # `Samen.Web.Reads.tree!/3` (T54/WS-G) rendered through `Samen.UI.tree/1`.
  #
  # ## Framework-first (T54)
  #
  # This LiveView is THIN wiring over two framework primitives — it re-implements neither the
  # depth-bounded/cycle-safe/per-parent-bounded hierarchy walk nor the nested render:
  #
  #   * READ — `Samen.Web.Work.Reads.tasks_tree/4` builds a `%Samen.Web.Tree{}` via `tree!/3`: the
  #     Task hierarchy walked from the TRUE roots (or a `?focus=` drill-in node), org-scoped AT
  #     EVERY LEVEL by construction (unconditional OrgScope — the T50 boundary), depth-bounded,
  #     cycle-safe, per-parent-bounded.
  #   * RENDER — `Samen.UI.tree/1` lays that `%Tree{}` out as nested expandable nodes; this module
  #     supplies only the Work-specific `:node` (task title/status) and the drill-in nav params.
  #     Any other self-referential domain reuses `tree/1` with its own node slot at ≈0 LOC.
  #
  # ## No-JS drill-in floor (ADR-042/T113)
  #
  # A `truncated` node (children not loaded — hit the depth cap or node budget) exposes a real
  # `?focus=<id>` link on this same route that RE-ROOTS the walk at that node via ordinary GET, so
  # a JS-off client descends deeper without any JS. Loaded subtrees collapse/expand via native
  # `<details>`. A hostile/garbage `?focus=` is a bounded uuid string — an unresolvable id simply
  # yields an empty subtree, never a crash.
  #
  # ## Masking
  #
  # Tasks are NON-PII (no vault field on a node) and the structural key `:parent_id` is non-vaulted
  # (`tree!/3` would REFUSE a vaulted parent field via `Samen.Web.Reads.MaskedGroupKeyError`), so no
  # node field masks and no per-plane masking proof is required for this surface. Reads still ride
  # Ash/OrgScope.
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Work.Live, only: [assign_mount: 2, work_sidebar: 1, work_path: 1]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1, return_path: 1]

  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Tree
  alias Samen.Web.Work.Reads
  alias Samen.Web.TenantActor
  require TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    org_id = CurrentOrg.resolve(socket.assigns[:samen_mount], params, session)
    focus = parse_focus(Map.get(params, "focus"))
    {:ok, socket |> assign(org_id: org_id, focus: focus) |> LoadOnce.mounted(session, {org_id, focus}, &load(&1, org_id))}
  end

  @impl true
  def handle_params(params, uri, socket) do
    org_id = Samen.Web.CurrentOrg.reresolve(socket, params)
    focus = parse_focus(Map.get(params, "focus"))
    {:noreply, socket |> assign(org_id: org_id, focus: focus, return_to: return_path(uri)) |> LoadOnce.params({org_id, focus}, &load(&1, org_id))}
  end

  @doc false
  def load(socket, org_id, focus \\ nil)

  def load(socket, nil, _focus) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: CurrentOrg.no_org?(socket.assigns[:samen_mount], nil),
      org_id: nil,
      focus: nil,
      tree: %Tree{roots: [], parent_field: :parent_id},
      total_nodes: 0,
      load_error: nil
    )
    |> assign(acting_scope: nil, actor_state: :ok)
    |> assign_nav(nil)
  end

  # ADR-045 §4.4 - WHO acts: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never
  # `Mount.scope/2`'s fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is read.
  def load(socket, org_id, focus) do
    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> load_for(socket, org_id, focus, socket.assigns.acting_scope)
      {:refused, socket} -> load_refused(socket, org_id, focus)
    end
  end

  # Acting again with no URL to patch to (`Samen.Web.TenantActor`, the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: _}} = socket), do: load(socket, socket.assigns.org_id, nil)

  # The refused state an OPEN page falls into when the guard stops an event (`Samen.Web.TenantActor.recheck_event/3`): the
  # same load a refused navigation does, so nothing the page loaded for the person it acted for is kept.
  @doc false
  def actor_lost(%{assigns: %{org_id: _}} = socket), do: load_refused(socket, socket.assigns.org_id, nil)

  defp load_refused(socket, org_id, focus) do
    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      focus: focus || socket.assigns[:focus],
      tree: %Tree{roots: [], parent_field: :parent_id},
      total_nodes: 0,
      load_error: nil
    )
    |> assign_nav(org_id)
  end

  defp load_for(socket, org_id, focus, scope) do
    mount = socket.assigns.samen_mount
    focus = focus || socket.assigns[:focus]

    # A failed walk is the kit error state (retry), never "No tasks".
    {tree, load_error} =
      case Reads.tasks_tree_result(mount, scope, focus) do
        {:ok, %{tree: tree}} -> {tree, nil}
        {:error, :unavailable} -> {%Tree{roots: [], parent_field: :parent_id}, Samen.Web.Reads.Guard.message()}
        {:error, _denied} -> {%Tree{roots: [], parent_field: :parent_id}, nil}
      end

    socket
    |> ensure_return_to()
    |> assign(
      no_org: false,
      org_id: org_id,
      focus: focus,
      tree: tree,
      total_nodes: tree.node_count,
      load_error: load_error
    )
    |> assign_nav(org_id)
  end

  defp ensure_return_to(socket) do
    if Map.has_key?(socket.assigns, :return_to), do: socket, else: assign(socket, return_to: nil)
  end

  # The expand-link query prefix (keeps `?org=` on the drill-in link) + the "back to roots"
  # link — both real GETs, the no-JS floor.
  defp assign_nav(socket, org_id) do
    prefix = if org_id, do: "org=#{org_id}&", else: ""

    assign(socket,
      expand_prefix: prefix,
      roots_href: if(org_id, do: "?org=#{org_id}", else: "?")
    )
  end

  # `?focus=` is a bounded uuid string; a non-uuid is ignored (walk the roots), never trusted.
  defp parse_focus(value) when is_binary(value) do
    case Ecto.UUID.cast(String.trim(value)) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp parse_focus(_), do: nil

  @impl true
  TenantActor.refuse_events()

  def handle_event("retry_load", _params, socket),
    do: {:noreply, load(socket, socket.assigns.org_id, socket.assigns.focus)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="work-tree">
      <.app_shell>
        <:sidebar>
          <.work_sidebar mount={@samen_mount} org_id={@org_id} active={:work_tree} return_to={@return_to} />
        </:sidebar>

        <.topbar title={gettext("Tree")} crumbs={crumbs(@samen_mount, @org_id, gettext("Tree"))} />

        <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

        <%= cond do %>
        <% @no_org -> %>
          <.no_org_card mount={@samen_mount} />
        <% @actor_state in [:denied, :unavailable] -> %>
          <.actor_refused state={@actor_state} title={gettext("Task tree")} nothing={gettext("there is no task tree to show")} />
        <% true -> %>
          <span id="org-banner" style="display:none">{gettext("Work org: %{org_id}", org_id: @org_id)}</span>

          <div class="metrics">
            <.metric label={gettext("Tasks in view")} value={@total_nodes} sub={gettext("hierarchical, depth-bounded")} error={!!@load_error}>
              <:icon>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8">
                  <path d="M5 4v6a2 2 0 002 2h4M5 12v4a2 2 0 002 2h4" />
                </svg>
              </:icon>
            </.metric>
          </div>

          <div class="wrap">
            <p :if={@focus} class="tree-focus-note">
              {gettext("Viewing a sub-tree.")} <a href={@roots_href} rel="nofollow" class="tree-drill">{gettext("↑ back to all tasks")}</a>
            </p>

            <.tree
              id="work-tree-view"
              tree={@tree}
              label={gettext("Task hierarchy")}
              empty_text={gettext("No tasks")}
              error={@load_error}
              retry_event="retry_load"
              expand_param="focus"
              expand_prefix={@expand_prefix}
            >
              <:node :let={node}>
                <a href={"#{work_path(@samen_mount)}/tasks/#{node.id}?org=#{@org_id}"} class="mono tree-task-name" id={"tree-task-#{node.id}"}>{node.record.title || "(untitled)"}</a>
                <.pill variant={status_variant(node.record.status)}>{status_label(node.record.status)}</.pill>
              </:node>
            </.tree>
          </div>
        <% end %>
      </.app_shell>
    </div>
    """
  end

  defp crumbs(mount, org_id, leaf), do: [CurrentOrg.name(mount, org_id), gettext("Work"), leaf]

  defp status_variant(:pending), do: "mut"
  defp status_variant(:in_progress), do: "info"
  defp status_variant(:completed), do: "ok"
  defp status_variant(:cancelled), do: "bad"
  defp status_variant(_), do: "mut"

  defp status_label(:pending), do: gettext("pending")
  defp status_label(:in_progress), do: gettext("in progress")
  defp status_label(:completed), do: gettext("completed")
  defp status_label(:cancelled), do: gettext("cancelled")
  defp status_label(other), do: Samen.UI.Names.name(other)
end
