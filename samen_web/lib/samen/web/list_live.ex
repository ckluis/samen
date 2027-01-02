defmodule Samen.Web.ListLive do
  @moduledoc """
  The list-ergonomics MIXIN (ADR-016 §2, WS-A design §1.1) — `use` it in any mounted
  LiveView and the view inherits paginated/sorted/filtered/bulk-selectable reads with
  ≈0 vertical lines:

      use Samen.Web.ListLive,
        resource: Person,
        reads: &MyApp.Reads.contacts/3,
        sortable: [:display_name, :job_title],
        filter_fields: [:display_name]

  `choices: [status: [:open, :closed]]` adds a field with its values to pick from next to the filter box. The view names them for people with the
  `choices` of `list_view/1`; a field or a value that is not declared here is never asked of the database.

  `restore` (ADR-040 §5.8, T37h) additionally accepts `:write_scope` — a 1-arity
  `(scope) -> scope` elevator, default identity. Most resources' writes are gated the
  SAME as their reads (CRM `Person`: `RoleAtLeast :member` — the plain list `scope`
  already qualifies); a resource with a STRICTER write gate (Billing `Plan`:
  `RoleAtLeast :admin`) passes its own elevator (e.g.
  `write_scope: &Samen.Web.Billing.Reads.elevate_to_admin/1`) — the SAME elevation its
  other hand-authored write events (`new_plan`/`toggle_plan`/`delete`) already apply.

      def load(socket, org_id) do
        socket |> assign(org_id: org_id) |> init_list(mount, scope)
      end

  `init_list/3` seeds a `%Samen.Web.ListState{}`, runs the FIRST bounded read, assigns
  `:list_state` + `:page`, and (on a real mounted socket) attaches a `:handle_event`
  lifecycle hook that owns the `list_view/1` events — so the view needs NO
  `handle_event/3` clauses of its own for sort/filter/paginate/select/bulk, and its
  own clauses (for other events) keep working untouched (the hook `:cont`s anything it
  does not own). This is the LiveView-sanctioned "delegated events" pattern; a
  `use`-injected `handle_event/3` clause set would collide with the view's own.

  ## The reads contract (the read is BOUNDED by construction)

  `reads` is a 3-arity function `(mount, scope, %ListState{}) -> %Samen.Web.Page{}`,
  conventionally built on `Samen.Web.Reads.page!/3` — which ALWAYS applies
  `limit(page_size + 1)` and clamps `page_size` to `Samen.Web.Reads.max_page_size/0`.
  A list that adopts this mixin therefore cannot re-introduce an unbounded `read!`:
  every event re-runs the SAME bounded read with mutated state.

  ## Events owned by the hook

    * `"sort"`       — `%{"field" => f}`; `f` must name a declared `:sortable` field
      (matched against the BOUNDED compile-time list — user input never mints an
      atom); toggles asc/desc, resets to the first page.
    * `"filter"`     — `%{"filter" => q}`; sets the filter box, resets to page one.
    * `"choose"`     — `%{"only" => %{field => value}}`; narrows the list to one value of a `:choices` field (`""` = all), resets to page one.
    * `"clear_filters"` — no params; an empty filter box and no choice.
    * `"paginate"`   — `%{"dir" => "next" | "prev"}`; keyset next/prev via the
      server-side cursor stack (cursors never round-trip through the client).
    * `"select"`     — `%{"id" => id}`; toggles one row in the selection set.
    * `"select_all"` — toggles the CURRENT PAGE's rows in the selection set.
    * `"bulk"`       — `%{"action" => a}`; calls the view's `handle_bulk/3`
      (overridable; default no-op), then clears the selection and re-reads.
    * `"toggle_archived"` — no params; flips `%ListState{}.show_archived` (resets
      to the first page) and re-reads (ADR-040 §5.8, T37h). The caller's `reads/3`
      decides what the flag MEANS — conventionally a filter SWITCH (live rows when
      `false`, the `:archived` trash-only read when `true`; `Samen.Archival`'s
      `:archived` read is archived rows ONLY, not a union with the live set) — the
      mixin only carries the state, never issues an archived-aware query itself, so
      a `reads/3` that ignores the flag is unaffected (byte-identical to pre-T37h
      behavior).
    * `"restore"`    — `%{"id" => id}`; FAIL-HONEST: finds `id` among the CURRENT
      page's items and, only when `config.resource` is `Samen.Info.archivable?/1`,
      calls `Samen.Archival.restore/2` on it (scoped, never `authorize?: false`),
      then re-reads on success. A non-archivable resource, or an id not on the
      current page, is a no-op — never a crash (T37h; no per-vertical hand-wiring:
      any view riding this mixin inherits `restore` "for free" the moment its
      resource is archivable and its `reads/3` surfaces archived rows).
    * `"list_retry"` — no params; re-runs the read for the CURRENT `%ListState{}` (filter text,
      sort, cursor and selection are exactly as the failed attempt left them). The kit error
      state's "Try again" button fires it.

  ## The address keeps the list

  On a page of the router the filter text, the choices, the sort order and the archive switch are in the address of the page
  (`?filter=…&only_status=…&sort=…&dir=…&archived=1`), so a reload shows the same list and so does the way back from a record. What the page starts with is
  left out. Each change replaces the entry in the browser's history, so "back" leaves the page instead of undoing a filter letter by letter.
  It takes `use Phoenix.LiveView` above `use Samen.Web.ListLive`. The address is only a wish: a sort field the view does not name in `:sortable` is ignored. A filter text of more than 200 characters stays out of the address,
  and so do the place in the list and the selection: a reload starts at the first page.

  ## A failed read is not an empty list (WP6)

  `reread/2` runs the caller's `reads/3` through `Samen.Web.Reads.Guard`. When the read FAILS
  (it raised, or it returned a `%Page{error: :unavailable}`) the socket keeps the PREVIOUS
  `:page` (an empty one on the first read), keeps the new `:list_state` — so the filter text,
  sort and selection the user just made survive — and sets `:list_error` to a generic,
  value-free message. A view passes it to the kit:

      <.list_view page={@page} state={@list_state}
                  error={@list_error} retry_event="list_retry" ...>

  `:list_error` is `nil` after every successful read. A denial (`Ash.Error.Forbidden`) is not
  a failure: it yields an empty page, as it always did.

  ## Session replay (ADR-052 P2)

  `use Samen.Web.ListLive` also declares the replay keep-list for the events above
  (`sort`/`field`, `paginate`/`dir`, `bulk`/`action`, `select`/`restore` `id`), so a captured
  session records WHICH column was sorted and which way the page turned. The `filter` text is
  recorded as shape only.

  ## Masking posture

  The mixin moves STATE and re-runs the caller's read. It never renders, stringifies,
  or inspects a field value, and never touches the vault — masking rides entirely on
  the read path (`PiiResolution` inside the caller's `reads`) and the render path
  (`%Samen.Masked{}` → `••••` via `Phoenix.HTML.Safe`).
  """

  use Gettext, backend: Samen.Web.Gettext

  alias Samen.Web.ListState
  alias Samen.Web.Reads
  alias Samen.Web.Reads.Guard

  @hook_id :samen_list_live
  @address_params ~w(filter sort dir archived)
  @longest_filter 200
  @events ~w(sort filter choose clear_filters paginate select select_all bulk toggle_archived restore list_retry)

  defmacro __using__(opts) do
    # ADR-052 P2 — the replay keep-list's closed set for "sort": the view's literal `:sortable`
    # field names (a non-literal declaration keeps no sort value — shape only).
    sort_values = replay_sort_values(opts)

    # a view that says `use Phoenix.LiveView` after this, or not at all, has a list without an address
    address = if Macro.Env.lookup_import(__CALLER__, {:on_mount, 1}) != [], do: quote(do: on_mount({Samen.Web.ListLive, :address}))

    quote do
      @samen_list_opts unquote(opts)

      unquote(address)

      @doc false
      def __list_config__, do: Samen.Web.ListLive.build_config(@samen_list_opts)

      @doc """
      Seed the list state, run the first bounded read, and attach the list event hook.
      """
      def init_list(socket, mount, scope),
        do: Samen.Web.ListLive.init(socket, __MODULE__, mount, scope)

      @doc """
      Handle a `"bulk"` action over the selected row ids. Override in the view;
      the default is a no-op. Must return the socket.
      """
      def handle_bulk(_action, _ids, socket), do: socket

      defoverridable handle_bulk: 3

      # ADR-052 P2 — the session-replay keep-list for the events this mixin owns. Every kept
      # value is closed: the sort field is one of the view's `:sortable` names, the page
      # direction "next"/"prev", a row id a UUID. The bulk action (view-defined, open) is a bare
      # name, so only an integer/boolean/UUID would keep — a string action is shape only; the
      # free-text "filter" box is NOT listed (shape only). A client-chosen string never keeps.
      use Samen.Replay,
        keep_params: %{
          "sort" => [{"field", unquote(sort_values)}],
          "paginate" => [{"dir", ["next", "prev"]}],
          "bulk" => ["action"],
          "select" => ["id"],
          "restore" => ["id"]
        }
    end
  end

  @doc false
  # The literal `:sortable` atoms of a `use Samen.Web.ListLive` call, as strings (macro time).
  def replay_sort_values(opts) when is_list(opts) do
    case Keyword.get(opts, :sortable, [:id]) do
      fields when is_list(fields) ->
        if Enum.all?(fields, &is_atom/1), do: Enum.map(fields, &Atom.to_string/1), else: []

      _ ->
        []
    end
  end

  def replay_sort_values(_opts), do: []

  @doc false
  def build_config(opts) do
    reads = Keyword.fetch!(opts, :reads)
    sortable = Keyword.get(opts, :sortable, [:id])

    %{
      resource: Keyword.get(opts, :resource),
      reads: reads,
      sortable: sortable,
      filter_fields: Keyword.get(opts, :filter_fields, []),
      choices: Keyword.get(opts, :choices, []),
      default_sort: Keyword.get(opts, :default_sort, {hd(sortable), :asc}),
      page_size: Reads.bounded_page_size(Keyword.get(opts, :page_size, Reads.default_page_size())),
      # ADR-040 §5.8 (T37h) — `restore`'s write-scope elevator, default identity. ADR-045 §4.4
      # (S1a): now `(scope, socket) -> scope` so the elevator can re-derive the admin scope from
      # the socket's pinned principal (armed hosts derive the REAL membership role, never a
      # hardcoded `:admin`). See moduledoc.
      write_scope: Keyword.get(opts, :write_scope, fn scope, _socket -> scope end)
    }
  end

  @doc false
  # A page inside another one has no address of its own (`router: nil`): it starts as its view says, and changes none.
  def on_mount(:address, params, _session, %{router: router, private: %{lifecycle: _}} = socket) when is_map(params) and not is_nil(router) do
    {:cont,
     socket
     |> Phoenix.LiveView.put_private(:samen_list_address, %{params: list_params(params), uri: nil})
     |> Phoenix.LiveView.attach_hook(@hook_id, :handle_params, &__MODULE__.follow_address/3)}
  end

  def on_mount(:address, _params, _session, socket), do: {:cont, socket}

  @doc false
  # Every navigation tells the list its address. The one the list asked for itself stops here: the page already shows it, and the view would read all of it again.
  def follow_address(params, uri, socket) do
    address = %{params: list_params(params), uri: uri}
    own? = Map.get(socket.private.samen_list_address, :asked) == address.params
    socket = Phoenix.LiveView.put_private(socket, :samen_list_address, address)

    cond do
      not own? -> {:cont, socket}
      Map.has_key?(socket.assigns, :acting_uri) -> {:halt, Phoenix.Component.assign(socket, :acting_uri, uri)}
      true -> {:halt, socket}
    end
  end

  @doc """
  Initialize list state on `socket` for `view` (a module that `use`d this mixin):
  assigns `:list_state` + `:page` (the first bounded read) + the private read context,
  and attaches the `:handle_event` hook on a real mounted socket. Idempotent — a
  `handle_params` re-entry re-reads but never double-attaches.
  """
  def init(socket, view, mount, scope) do
    config = view.__list_config__()

    state = addressed(%ListState{sort: config.default_sort, page_size: config.page_size}, config, address_params(socket))

    socket
    |> Phoenix.Component.assign(:samen_list_ctx, %{view: view, mount: mount, scope: scope})
    |> reread(state)
    |> maybe_attach_hook()
  end

  @doc """
  The `:handle_event` lifecycle hook: `{:halt, socket}` for the list events this mixin
  owns, `{:cont, socket}` for everything else (the view's own `handle_event/3` runs).
  """
  def on_event(event, params, socket) when event in @events do
    {:noreply, socket} = handle_list_event(event, params, socket)
    {:halt, socket}
  end

  def on_event(_event, _params, socket), do: {:cont, socket}

  @doc """
  Handle one list event — the hook target, also directly callable (and directly
  tested) on a harness-built socket. Returns `{:noreply, socket}`.
  """
  # A socket with no list context, or one whose scope is nil, has nobody to act for: every list event is
  # a no-op refusal (it reads nothing, it writes nothing). `refuse/1` is how a surface that was denied
  # (or whose actor lookup failed) takes the context away, so the scope of the person/org it acted for
  # BEFORE the denial can never be reused by a later event.
  def handle_list_event(event, params, socket) do
    if refused?(socket) do
      {:noreply, socket}
    else
      {:noreply, socket} = do_list_event(event, params, socket)
      {:noreply, to_address(socket)}
    end
  end

  defp refused?(socket) do
    case socket.assigns[:samen_list_ctx] do
      %{scope: scope} when not is_nil(scope) -> false
      _ -> true
    end
  end

  defp do_list_event("sort", %{"field" => field}, socket) do
    %{state: state, config: config} = list_assigns(socket)

    case bounded_field(config.sortable, field) do
      nil ->
        {:noreply, socket}

      sort_field ->
        state = %{state | sort: toggle_sort(state.sort, sort_field), cursor: nil, cursor_stack: []}
        {:noreply, reread(socket, state)}
    end
  end

  defp do_list_event("filter", params, socket) do
    %{state: state} = list_assigns(socket)
    filter = filter_param(params)
    socket = reread(socket, %{state | filter: filter, cursor: nil, cursor_stack: []})
    emit_search_used(socket, filter)
    {:noreply, socket}
  end

  defp do_list_event("choose", %{"only" => only}, socket) when is_map(only) do
    %{state: state, config: config} = list_assigns(socket)
    {:noreply, reread(socket, %{state | chosen: chosen(config, &only[&1]), cursor: nil, cursor_stack: []})}
  end

  defp do_list_event("clear_filters", _params, socket) do
    %{state: state} = list_assigns(socket)
    {:noreply, reread(socket, %{state | filter: "", chosen: %{}, cursor: nil, cursor_stack: []})}
  end

  defp do_list_event("paginate", %{"dir" => "next"}, socket) do
    %{state: state} = list_assigns(socket)
    page = socket.assigns.page

    if page.has_more and page.next_cursor != nil do
      state = %{
        state
        | cursor_stack: [state.cursor | state.cursor_stack],
          cursor: page.next_cursor
      }

      {:noreply, reread(socket, state)}
    else
      {:noreply, socket}
    end
  end

  defp do_list_event("paginate", %{"dir" => "prev"}, socket) do
    %{state: state} = list_assigns(socket)

    case state.cursor_stack do
      [] -> {:noreply, socket}
      [prev | rest] -> {:noreply, reread(socket, %{state | cursor: prev, cursor_stack: rest})}
    end
  end

  defp do_list_event("paginate", _params, socket), do: {:noreply, socket}

  defp do_list_event("select", %{"id" => id}, socket) do
    %{state: state} = list_assigns(socket)

    selected =
      if MapSet.member?(state.selected, id),
        do: MapSet.delete(state.selected, id),
        else: MapSet.put(state.selected, id)

    {:noreply, assign_state(socket, %{state | selected: selected})}
  end

  defp do_list_event("select_all", _params, socket) do
    %{state: state} = list_assigns(socket)
    page_ids = MapSet.new(socket.assigns.page.items, & &1.id)

    selected =
      if MapSet.subset?(page_ids, state.selected),
        do: MapSet.difference(state.selected, page_ids),
        else: MapSet.union(state.selected, page_ids)

    {:noreply, assign_state(socket, %{state | selected: selected})}
  end

  defp do_list_event("bulk", %{"action" => action}, socket) do
    %{state: state, view: view} = list_assigns(socket)

    socket = view.handle_bulk(action, MapSet.to_list(state.selected), socket)
    state = %{socket.assigns.list_state | selected: MapSet.new()}
    {:noreply, reread(socket, state)}
  end

  # ADR-040 §5.8 (T37h) — the archived-filter toggle. Resets to the first page (the
  # underlying result SET changes shape when archived rows join/leave it, so a stale
  # cursor from the other filter state would be meaningless).
  defp do_list_event("toggle_archived", _params, socket) do
    %{state: state} = list_assigns(socket)

    state = %{state | show_archived: not state.show_archived, cursor: nil, cursor_stack: []}
    {:noreply, reread(socket, state)}
  end

  # ADR-040 §5.8 (T37h) — FAIL-HONEST restore: only a resource that is actually
  # `Samen.Info.archivable?/1` is touched (a non-archivable resource's `restore` is a
  # structural no-op, never a crash — the same "the write only fires when it can
  # succeed" posture `handle_list_event/3`'s other clauses already carry). The record
  # must be on the CURRENT page (never an unbounded lookup) — the same "only what
  # `reads/3` already surfaced" discipline `select`/`select_all` use.
  #
  # `config.resource` is a HOST-AGNOSTIC name (e.g. `Plan`, unaliased — samen_web is
  # mounted by demo/driftwood/pawchart, each with its OWN concrete `<Namespace>.Plan`
  # module; the framework cannot know which at compile time). Every OTHER consumer
  # resolves it the same way: `Samen.Web.Mount.resource(mount, config.resource)`
  # (`Module.concat/2` — see `Reads.plans_page/3`'s `Mount.resource(mount, Plan)`) —
  # `Samen.Info.archivable?/1` must run on THAT resolved module, never the bare name.
  defp do_list_event("restore", %{"id" => id}, socket) do
    %{mount: mount, scope: scope, config: config, state: state} = list_assigns(socket)
    resource = config.resource && Samen.Web.Mount.resource(mount, config.resource)

    if resource && Samen.Info.archivable?(resource) do
      case Enum.find(socket.assigns.page.items, &(to_string(&1.id) == id)) do
        nil -> {:noreply, socket |> reread(state) |> say(gettext("Nothing was restored: that record is no longer on this page."))}
        record -> restore_and_reread(record, config.write_scope.(scope, socket), state, socket)
      end
    else
      {:noreply, socket}
    end
  end

  defp do_list_event("list_retry", _params, socket) do
    %{state: state} = list_assigns(socket)
    {:noreply, reread(socket, state)}
  end

  defp do_list_event(_event, _params, socket), do: {:noreply, socket}

  @doc """
  Take the read/write context away (a denied or unavailable actor): every list event becomes a no-op
  refusal, the hook stays attached and keeps halting the events it owns.
  """
  @spec refuse(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refuse(socket), do: Phoenix.Component.assign(socket, :samen_list_ctx, nil)

  @doc "The list events this mixin owns (the hook halts exactly these)."
  def events, do: @events

  # -- the address ---------------------------------------------------------------

  # A choice is in the address as `only_<field>`.
  defp list_params(params), do: Map.filter(params, fn {name, _value} -> name in @address_params or String.starts_with?(name, "only_") end)

  defp address_params(%{private: %{samen_list_address: %{params: params}}}), do: params
  defp address_params(_socket), do: %{}

  defp addressed(state, config, params) do
    field = bounded_field(config.sortable, params["sort"])

    %{
      state
      | filter: filter_param(params),
        chosen: chosen(config, &params["only_#{&1}"]),
        sort: if(field, do: {field, if(params["dir"] == "desc", do: :desc, else: :asc)}, else: state.sort),
        show_archived: params["archived"] == "1"
    }
  end

  # The event may have sent the person elsewhere already (`redirected`): then there is no address of this page to change.
  defp to_address(%{private: %{samen_list_address: %{uri: uri, params: now}}, redirected: nil} = socket) when is_binary(uri) do
    %{state: state, config: config} = list_assigns(socket)
    wanted = state_params(state, config)

    if wanted == now do
      socket
    else
      %URI{path: path, query: query} = URI.parse(uri)
      query = (query || "") |> URI.decode_query() |> Map.drop(Map.keys(now)) |> Map.merge(wanted) |> URI.encode_query()

      socket
      |> Phoenix.LiveView.put_private(:samen_list_address, %{uri: uri, params: now, asked: wanted})
      |> Phoenix.LiveView.push_patch(to: if(query == "", do: path, else: "#{path}?#{query}"), replace: true)
    end
  end

  defp to_address(socket), do: socket

  defp state_params(%ListState{sort: {field, dir}} = state, config) do
    sort = if state.sort == config.default_sort, do: %{}, else: %{"sort" => Atom.to_string(field), "dir" => Atom.to_string(dir)}
    filter = if state.filter == "" or String.length(state.filter) > @longest_filter, do: %{}, else: %{"filter" => state.filter}
    chosen = Map.new(state.chosen, fn {field, value} -> {"only_#{field}", to_string(value)} end)
    sort |> Map.merge(filter) |> Map.merge(chosen) |> Map.merge(if state.show_archived, do: %{"archived" => "1"}, else: %{})
  end

  # What is picked of each declared field: the declared value of that text, and nothing for any other.
  defp chosen(config, asked) do
    for {field, values} <- config.choices, text = asked.(Atom.to_string(field)), value <- values, to_string(value) == text, into: %{}, do: {field, value}
  end

  # -- internals ---------------------------------------------------------------

  # Re-run the BOUNDED read for `state` and assign `:list_state` + `:page`. The read is
  # the caller's `reads/3`, which returns a `%Page{}` built by `Samen.Web.Reads.page!/3`
  # (limit always applied) — the mixin never issues an unbounded read.
  defp reread(socket, %ListState{} = state) do
    %{view: view, mount: mount, scope: scope, config: config} = list_assigns(socket)

    case Guard.run(view, scope, fn -> config.reads.(mount, scope, state) end) do
      {:ok, %Samen.Web.Page{error: error}} when not is_nil(error) ->
        reread_failed(socket, state)

      {:ok, page} ->
        socket
        |> Phoenix.Component.assign(:list_state, state)
        |> Phoenix.Component.assign(:list_error, nil)
        |> Phoenix.Component.assign(:page, %{page | prev_cursor: List.first(state.cursor_stack)})

      {:error, :forbidden} ->
        reread_denied(socket, state)

      {:error, :unavailable} ->
        reread_failed(socket, state)
    end
  end

  # The read failed (a raise, or a `%Page{error: :unavailable}` the read itself built). Keep
  # what the user was looking at and what they typed; say so; offer a retry.
  defp reread_failed(socket, state) do
    socket
    |> Phoenix.Component.assign(:list_state, state)
    |> Phoenix.Component.assign(:list_error, Guard.message())
    |> Phoenix.Component.assign(:page, failed_page(socket, state))
  end

  # The page a failed read leaves behind: what the user was looking at, flagged `error:
  # :unavailable` so `list_view` shows the error state even on a screen that was never wired to
  # `:list_error` (a first read that fails is otherwise an empty page = an empty-state lie).
  defp failed_page(socket, state) do
    case socket.assigns[:page] do
      %Samen.Web.Page{} = page -> %{page | error: :unavailable}
      _ -> %Samen.Web.Page{page_size: state.page_size, error: :unavailable}
    end
  end

  # An authorization denial is a denial, not an outage: the same empty page it always was.
  defp reread_denied(socket, state) do
    socket
    |> Phoenix.Component.assign(:list_state, state)
    |> Phoenix.Component.assign(:list_error, nil)
    |> Phoenix.Component.assign(:page, Guard.failed_page(state, :forbidden))
  end

  # The `search.used` framework choke point (WS-B / G12, design §4.2). Every list view
  # that `use`s this mixin inherits emission at 0 LOC — a non-blank filter box query IS a
  # search. Best-effort (a track failure never affects the re-read that already ran) and
  # token-blind by construction: only the BOUNDED surface (the mount kind) + an integer
  # result count travel — the query TEXT is NEVER forwarded (it is a freeform string the
  # capture boundary would refuse; this source never even builds it). A blank filter (the
  # "clear search" case) emits nothing.
  defp emit_search_used(socket, filter) when is_binary(filter) and filter != "" do
    ctx = socket.assigns[:samen_list_ctx]
    org_id = socket.assigns[:org_id]

    if is_binary(org_id) and org_id != "" and match?(%{mount: %{scope_kind: _}}, ctx) do
      result_count = length(socket.assigns.page.items)

      _ =
        Samen.Analytics.Sources.search_used(org_id, ctx.mount.scope_kind,
          result_count: result_count
        )
    end

    :ok
  end

  defp emit_search_used(_socket, _filter), do: :ok

  # Scoped restore (never `authorize?: false` — the actor's own write policy governs,
  # same as every other mixin-triggered write). On success, re-read (the row leaves
  # the archived set / rejoins the live set, so the current page must reflect that).
  # On failure (e.g. `{:error, :restore_conflict}` — a live row now claims the unique
  # slot, §5.3), the row still shows archived and the page says why.
  defp restore_and_reread(record, scope, state, socket) do
    case Samen.Archival.restore(record, scope: scope) do
      {:ok, _restored} -> {:noreply, reread(socket, state)}
      {:error, :restore_conflict} -> {:noreply, say(socket, gettext("Not restored: another record has taken its place since it was archived."))}
      {:error, _reason} -> {:noreply, say(socket, gettext("The record could not be restored. Nothing was changed."))}
    end
  end

  defp say(socket, text), do: Phoenix.LiveView.put_flash(socket, :error, text)

  defp assign_state(socket, state), do: Phoenix.Component.assign(socket, :list_state, state)

  defp list_assigns(socket) do
    %{view: view, mount: mount, scope: scope} = socket.assigns.samen_list_ctx

    %{
      view: view,
      mount: mount,
      scope: scope,
      config: view.__list_config__(),
      state: socket.assigns[:list_state] || %ListState{}
    }
  end

  # Match user input against the BOUNDED compile-time sortable list — never
  # `String.to_atom/1` on client input.
  defp bounded_field(sortable, field) when is_binary(field),
    do: Enum.find(sortable, fn f -> Atom.to_string(f) == field end)

  defp bounded_field(_sortable, _field), do: nil

  defp toggle_sort({field, :asc}, field), do: {field, :desc}
  defp toggle_sort({field, :desc}, field), do: {field, :asc}
  defp toggle_sort(_current, field), do: {field, :asc}

  defp filter_param(%{"filter" => q}) when is_binary(q), do: q
  defp filter_param(%{"value" => q}) when is_binary(q), do: q
  defp filter_param(_), do: ""

  # Attach the handle_event hook on a REAL mounted socket (one with a lifecycle in
  # `socket.private`). The bare `%Socket{}` the test harness builds has no lifecycle —
  # there the handler is invoked directly (`handle_list_event/3`), same code path.
  defp maybe_attach_hook(%Phoenix.LiveView.Socket{private: %{lifecycle: lifecycle}} = socket) do
    if Enum.any?(lifecycle.handle_event, &(&1.id == @hook_id)) do
      socket
    else
      Phoenix.LiveView.attach_hook(socket, @hook_id, :handle_event, &__MODULE__.on_event/3)
    end
  end

  defp maybe_attach_hook(socket), do: socket
end
