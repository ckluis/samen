defmodule Samen.Web.Search.SearchLive do
  @moduledoc """
  The framework ⌘K SEARCH page (WS-E E4.3; ADR-027) — mounted at `/search` by
  `Samen.Web.Router.samen_search_routes/3`. Zero authored search LiveViews per vertical:
  this one page drives the `Samen.UI.command_palette` over the KERNEL `Samen.Search`
  engine for whatever resources the mount's domain registered in its `SearchIndex`.

  ## What it wires (and what it does NOT re-implement)

    * The QUERY is the kernel `Samen.Search.query/3` — registry-gated, org-scoped,
      ranked, bounded, and per-plane PII-projected. This LiveView adds NO query logic;
      it hands the mount's facts (candidate resources, the `SearchIndex` module, the
      repo) and the acting scope to the engine.
    * The RENDER is `Samen.UI.command_palette/1`, which shows ONLY the engine's bounded
      NON-PII `display` allowlist — the masking guarantee lives at the query seam, so
      this surface cannot re-introduce a leak.

  ## Plane posture

  On the operator plane the SAME page runs the SAME engine — every result row's vaulted
  fields are `%Samen.Masked{}` (`••••`) by construction (the E4.2 red-path proves it).
  The palette renders identically on either plane; only the resolver decides
  clear-vs-`••••`.
  """
  use Phoenix.LiveView
  use Gettext, backend: Samen.Web.Gettext

  import Samen.UI
  import Samen.Web.Live, only: [assign_mount: 2]
  import Samen.Web.CurrentOrg, only: [acting_as_banner: 1, no_org_card: 1]

  alias Samen.Search
  alias Samen.Web.CurrentOrg
  alias Samen.Web.LoadOnce
  alias Samen.Web.Mount
  alias Samen.Web.Reads.Guard
  alias Samen.Web.TenantActor
  import Samen.Web.TenantActor.Components, only: [actor_refused: 1]
  require TenantActor

  @limit 20

  @impl true
  def mount(params, session, socket) do
    socket = assign_mount(socket, session)
    mount = socket.assigns[:samen_mount]
    org_id = CurrentOrg.resolve(mount, params, session)
    q = params["q"] || ""

    socket =
      socket
      |> assign(:return_to, nil)
      |> LoadOnce.mounted(session, {org_id, q}, &load(&1, org_id, q))

    {:ok, socket}
  end

  # `return_to` is the CURRENT page's path, so the org switcher can bring the operator back
  # here. It comes from the request URI, in `handle_params/3`, like every other framework
  # LiveView — `mount/3` used to derive it from the params MAP, which `return_path/1` (a URI
  # function) can never read, so it was always nil (found by dialyzer, issue #73).
  @impl true
  def handle_params(params, uri, socket) do
    org_id = CurrentOrg.reresolve(socket, params)
    socket = assign(socket, :return_to, CurrentOrg.return_path(uri))
    q = params["q"] || ""
    {:noreply, LoadOnce.params(socket, {org_id, q}, &load(&1, org_id, q))}
  end

  @doc """
  Assign the page state for `org_id` + term `q`: the acting org, the echoed term, and
  the ranked masked-safe results from the engine. Exposed as the framework page-load
  seam (the same shape the render harness drives).
  """
  def load(socket, org_id, q \\ "")

  def load(socket, nil, q) do
    socket
    |> Phoenix.Component.assign(org_id: nil, q: q, acting_scope: nil, actor_state: :ok)
    |> assign_results({:ok, []})
  end

  # WHO searches: the signed-in person's resolved membership role (`Samen.Web.TenantActor`), never `Mount.scope/2`'s
  # fixed `:member`. A denial or a failed lookup is a STATE of the page: nothing is searched. Searching is a read open to
  # every role (a viewer included); the engine ranks, scopes and masks for the person's own scope.
  def load(socket, org_id, q) do
    socket = Phoenix.Component.assign(socket, org_id: org_id, q: q)

    case TenantActor.assign_actor(socket, org_id) do
      {:ok, socket} -> assign_results(socket, run(socket.assigns[:samen_mount], socket.assigns.acting_scope, q))
      {:refused, socket} -> assign_results(socket, {:ok, []})
    end
  end

  # Acting again with no URL to patch to (the "Check again" button): the same load a navigation does.
  @doc false
  def actor_regained(%{assigns: %{org_id: org_id, q: q}} = socket), do: load(socket, org_id, q)

  # The refused state an OPEN page falls into when the guard stops an event: no result is kept.
  @doc false
  def actor_lost(socket), do: assign_results(socket, {:ok, []})

  # A FAILED engine read is not "No matches." (WP6, audit F22): `search_error` makes the palette
  # show the kit error state (with a retry that re-runs the same term); `results` is `[]`.
  defp assign_results(socket, {:ok, results}),
    do: Phoenix.Component.assign(socket, results: results, search_error: nil)

  defp assign_results(socket, {:error, :unavailable}),
    do: Phoenix.Component.assign(socket, results: [], search_error: Guard.message())

  defp assign_results(socket, {:error, _denied}),
    do: Phoenix.Component.assign(socket, results: [], search_error: nil)

  @impl true
  TenantActor.refuse_events()

  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, search(socket, q)}
  end

  def handle_event("retry_search", _params, socket) do
    {:noreply, load(socket, socket.assigns.org_id, socket.assigns.q)}
  end

  # The term goes to the address, in place of the one before, and the navigation searches: a reload and the way back from a hit show the same hits.
  # A page that has no address (inside another one) searches where it is.
  defp search(%{router: router, assigns: %{acting_uri: uri}} = socket, q) when not is_nil(router) and is_binary(uri) do
    %URI{path: path, query: query} = URI.parse(uri)
    query = (query || "") |> URI.decode_query() |> Map.delete("q") |> Map.merge(if(q == "", do: %{}, else: %{"q" => q})) |> URI.encode_query()
    push_patch(socket, to: if(query == "", do: path, else: "#{path}?#{query}"), replace: true)
  end

  defp search(socket, q), do: load(socket, socket.assigns.org_id, q)

  # The one call into the engine — mount facts + acting scope in, ranked masked-safe
  # results out. No org / blank term → no results (the engine is fail-closed anyway).
  defp run(%Mount{} = mount, %Samen.Scope{} = scope, q) do
    Guard.run(:search_query, scope, fn ->
      Search.query(scope, q,
        resources: searchable_resources(mount),
        search_index: Mount.resource(mount, SearchIndex),
        repo: mount.repo,
        limit: @limit
      )
    end)
  end

  defp run(_mount, _no_scope, _q), do: {:ok, []}

  # The candidate resources are the mount domain's resources MINUS the registry itself.
  defp searchable_resources(%Mount{domain: domain} = mount) do
    index = Mount.resource(mount, SearchIndex)

    domain
    |> Ash.Domain.Info.resources()
    |> Enum.reject(&(&1 == index))
  end

  # Where a hit leads: the page of that record in the same app. Support's view of a tenant has pages of its own, so there a hit is text.
  defp hit_path(%Mount{plane: %{kind: :tenant}} = mount, org_id, hit) do
    case mount |> Mount.label(:__router__, nil) |> Samen.UI.Routes.for() |> Samen.UI.Routes.record_path(hit.resource, hit.id) do
      nil -> nil
      path -> path <> "?" <> URI.encode_query(org: org_id)
    end
  end

  defp hit_path(_mount, _org_id, _hit), do: nil

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell>
      <:sidebar>
        <.sidebar
          title={CurrentOrg.name(@samen_mount, @org_id)}
          subtitle={gettext("Search")}
          logo={Mount.label(@samen_mount, :glyph, "S")}
        >
          <:search>
            <.search_box org_id={@org_id} />
          </:search>
          <.module_nav mount={@samen_mount} org_id={@org_id} active={:search}>
            <:extra><.host_nav_extra mount={@samen_mount} org_id={@org_id} /></:extra>
          </.module_nav>

          <:footer>
            <.account_footer mount={@samen_mount} org_id={@org_id} initials="S" />
          </:footer>
        </.sidebar>
      </:sidebar>

      <.topbar title={gettext("Search")} crumbs={[gettext("Search")]} />

      <.acting_as_banner mount={@samen_mount} org_id={@org_id} acting_as={@samen_acting_as} />

      <%= if is_nil(@org_id) do %>
        <.no_org_card mount={@samen_mount} />
      <% else %>
        <.actor_refused :if={@actor_state in [:denied, :unavailable]} state={@actor_state} title={gettext("Search")} nothing={gettext("there is nothing to search")} />
        <div :if={@actor_state == :ok} class="pane">
          <.command_palette id="cmdk" q={@q} results={@results} href={&hit_path(@samen_mount, @org_id, &1)} event="search" error={@search_error} retry_event="retry_search" />
        </div>
      <% end %>
    </.app_shell>
    """
  end
end
