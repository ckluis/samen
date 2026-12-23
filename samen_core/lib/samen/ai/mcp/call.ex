defmodule Samen.AI.Mcp.Call do
  @moduledoc """
  Runs one generated MCP tool (`Samen.AI.Mcp.Tools`) for a caller.

  The read is Ash's, with the key's own actor: the resource's policies, the framework's API-key scope policy and the
  organization scope all answer, exactly as for the JSON:API request this tool mirrors. It never passes
  `authorize?: false`. What a caller may call is decided first, by the same source as the list: `Samen.Api.Help.allowed/2`
  (the gate, see `run/5`); Ash's authorization on the read is the belt behind it.

  The query carries the egress read context (`Samen.Api.PiiResolution.egress_context_key/0`): every vault-routed
  field stays masked, a tenant key over its own organization included. The record is then projected to `id` plus the
  attributes `Samen.Api.Help.shown_attributes/1` names, and the vault-routed values come ONLY from the `:mcp` seal of
  `Samen.AI.Chokepoint` (`••••`, grants never apply). The assembled result passes the `:mcp` metadata scrub.

  A list orders by primary key and pages with a keyset cursor that is the id of the last record, nothing else.

  Errors are `{:error, %{"code" => code, "hint" => hint, "help" => help_path}}`: the code is one of `forbidden`,
  `not_found`, `invalid_argument`, `required`, `service_unavailable`, `key_has_no_scopes`, `generic`, and the hint is the
  fixed sentence of `Samen.Api.Help.ErrorHints`. No reason, exception text or client input is echoed. A tool name that
  is not in the vocabulary answers what a tool the caller may not use answers.
  """

  alias Samen.AI.Chokepoint
  alias Samen.AI.Mcp.{Schema, Scrub, Tools}
  alias Samen.Api.Help
  alias Samen.Api.Help.ErrorHints
  alias Samen.Api.PiiResolution
  alias Samen.Observability.Failure
  alias Samen.Pii.Info

  @mask Samen.Masked.mask()
  @default_help "/api/help"
  @to_one_read 2

  @typedoc "A tool error as the wire carries it."
  @type error :: %{String.t() => String.t()}

  @doc """
  Run the tool `name` with `args` (a map of JSON values) as `actor` over `router`.

  The first step, for every name known or not, is the survey of `Samen.Api.Help.allowed/2` for this caller: the answer
  is the one fixed refusal unless the name is in the vocabulary AND help lists its route for the caller. Only then are
  the arguments validated and the read run (with Ash's authorization on as well). An unknown name, a hidden tool, a
  hidden tool with bad arguments and a hidden tool with a bad cursor are one answer, and each did the same survey.
  """
  @spec run(term(), module(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(actor, router, name, args, opts \\ []) do
    help = Keyword.get(opts, :help, @default_help)
    allowed = survey(actor, router)

    case Tools.lookup(router, name) do
      {:ok, spec} ->
        if Tools.allowed_entry(allowed, spec),
          do: execute(actor, router, spec, args || %{}, help),
          else: failure(:forbidden, actor, help)

      :not_found ->
        failure(:forbidden, actor, help)

      {:error, :unavailable} ->
        failure(:service_unavailable, actor, help)
    end
  rescue
    e ->
      Failure.report(:mcp_call, nil, e)
      failure(:service_unavailable, actor, Keyword.get(opts, :help, @default_help))
  end

  @doc "The one refusal of a name `actor` may not call: what an unknown name and a hidden tool answer."
  @spec refusal(term(), keyword()) :: error()
  def refusal(actor, opts \\ []) do
    {:error, error} = failure(:forbidden, actor, Keyword.get(opts, :help, @default_help))
    error
  end

  @doc false
  # TEST-ONLY. The call without the help gate: the tool is found in the vocabulary and read under Ash's own
  # authorization alone, so a test can prove that Ash's answer and help's answer agree for every routed type (the
  # parity guard). It answers the one fixed refusal unless `config :samen_core, :mcp_ash_alone_for_test, true` is set,
  # which only a test configuration does; nothing in `run/5` reaches it.
  @spec run_ash_alone_for_test(term(), module(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def run_ash_alone_for_test(actor, router, name, args, opts \\ []) do
    help = Keyword.get(opts, :help, @default_help)

    if Application.get_env(:samen_core, :mcp_ash_alone_for_test, false) == true,
      do: ash_alone(actor, router, name, args, help),
      else: failure(:forbidden, actor, help)
  rescue
    e ->
      Failure.report(:mcp_call, nil, e)
      failure(:service_unavailable, actor, Keyword.get(opts, :help, @default_help))
  end

  defp ash_alone(actor, router, name, args, help) do
    case Tools.lookup(router, name) do
      {:ok, spec} -> execute(actor, router, spec, args || %{}, help)
      :not_found -> failure(:forbidden, actor, help)
      {:error, :unavailable} -> failure(:service_unavailable, actor, help)
    end
  end

  defp survey(actor, router), do: actor |> Help.allowed(router) |> Tools.allowed_index()

  defp execute(actor, router, spec, args, help) do
    case Schema.validate(spec.input, args) do
      :ok -> read(actor, router, spec, args, help)
      {:error, reason} -> failure(reason, actor, help)
    end
  end

  # --- the read --------------------------------------------------------------------------------------------------

  defp read(actor, router, spec, args, help) do
    result =
      case spec.route.type do
        :index -> list(actor, spec, args)
        :get -> get(actor, spec, args)
        related when related in [:get_related, :relationship] -> related(actor, spec, args)
      end

    case result do
      {:ok, data} -> seal(data, actor, help)
      {:error, :unpageable} -> failure(unpageable(router, spec), actor, help)
      {:error, error} -> failure(classify(error, spec), actor, help)
    end
  end

  # A read whose row cap only shows at call time answers the fixed `service_unavailable` and is reported once per tool of
  # a router (a caller cannot make the log grow by asking again).
  defp unpageable(router, spec) do
    key = {__MODULE__, :unpageable, router, spec.name}

    if :persistent_term.get(key, nil) == nil do
      :persistent_term.put(key, true)
      Failure.report(:mcp_call_unpageable, nil, :unpageable)
    end

    :service_unavailable
  end

  defp list(actor, spec, args) do
    {default, max} = Schema.page_bounds(spec.action)
    limit = Map.get(args, "limit", default) |> min(max)

    with {:ok, pk} <- Schema.primary_key(spec.resource),
         {:ok, cursor} <- cursor(Map.get(args, "after"), pk),
         {:ok, rows} <- read_page(actor, spec, args, pk, cursor, limit) do
      page(rows, limit, pk, &project(&1, spec.resource, actor))
    end
  end

  defp get(actor, spec, args) do
    with {:ok, pk} <- Schema.primary_key(spec.resource),
         {:ok, id} <- cast_id(args["id"], pk),
         {:ok, record} <-
           spec.resource
           |> base_query(spec, actor, args)
           |> Ash.Query.do_filter([{pk.name, id}])
           |> read_one(actor, spec) do
      case record do
        nil -> {:error, :not_found}
        row -> with {:ok, [projected]} <- project([row], spec.resource, actor), do: {:ok, %{"data" => projected}}
      end
    end
  end

  # A relationship route reads the parent with the route's action, then loads the destination through the
  # relationship, with the destination read carrying the same egress context.
  defp related(actor, spec, args) do
    with {:ok, pk} <- Schema.primary_key(spec.resource),
         {:ok, id} <- cast_id(args["id"], pk),
         %{destination: dest} = rel <- Ash.Resource.Info.public_relationship(spec.resource, spec.route.relationship),
         {:ok, dest_pk} <- Schema.primary_key(dest),
         {:ok, cursor} <- cursor(Map.get(args, "after"), dest_pk),
         {default, max} = Schema.page_bounds(spec.action),
         limit = Map.get(args, "limit", default) |> min(max),
         {:ok, dest_query} <- dest_query(dest, rel, actor, dest_pk, cursor, limit),
         {:ok, parent} <-
           spec.resource
           |> base_query(spec, actor, args)
           |> Ash.Query.do_filter([{pk.name, id}])
           |> Ash.Query.load([{rel.name, dest_query}])
           |> read_one(actor, spec) do
      case parent do
        nil ->
          {:error, :not_found}

        row ->
          rows = row |> Map.get(rel.name) |> List.wrap()
          project_fun = if spec.route.type == :relationship, do: &identifiers(&1, dest), else: &project(&1, dest, actor)
          page(rows, limit, dest_pk, project_fun)
      end
    else
      nil -> {:error, :not_found}
      other -> other
    end
  end

  defp dest_query(dest, rel, actor, pk, cursor, limit) do
    action = rel.read_action || Ash.Resource.Info.primary_action!(dest, :read).name

    query =
      dest
      |> Ash.Query.for_read(action, %{}, query_opts(dest, actor))
      |> select_for(dest, pk)

    # A to-one relationship serves one row, and the destination read is bounded: a has_one that matches several destination
    # rows (nothing in the data stops it) reads at most `@to_one_read` of them, the first by primary key, never all. The
    # bound is 2, not 1: Ash drops a limit of exactly 1 for a single parent (its plain read assumes one row), and only a
    # larger limit becomes the data layer's per-parent limit (a lateral join). A lateral join is the layer's own, so the
    # bound is set only when the source and the destination share a data layer (a join across two layers is not
    # expressible and Ash fails it); across layers the read is as before. The cursor still means "after that row".
    if rel.cardinality == :one, do: {:ok, to_one(query, rel, pk, cursor)}, else: order_and_page(query, pk, cursor, limit)
  end

  defp to_one(query, rel, pk, cursor) do
    query = query |> after_cursor(pk, cursor) |> Ash.Query.sort([{pk.name, :asc}])

    if Ash.DataLayer.data_layer(rel.source) == Ash.DataLayer.data_layer(rel.destination),
      do: Ash.Query.limit(query, @to_one_read),
      else: query
  end

  defp after_cursor(query, _pk, nil), do: query
  defp after_cursor(query, pk, cursor), do: Ash.Query.do_filter(query, [{pk.name, [greater_than: cursor]}])

  defp read_page(actor, spec, args, pk, cursor, limit) do
    with {:ok, query} <- order_and_page(base_query(spec.resource, spec, actor, args), pk, cursor, limit) do
      read_all(query, actor, spec, limit)
    end
  end

  defp base_query(resource, spec, actor, args) do
    action_args = Map.take(args, Enum.map(spec.action.arguments, &to_string(&1.name)))
    {:ok, pk} = Schema.primary_key(resource)

    resource
    |> Ash.Query.for_read(spec.action.name, action_args, query_opts(resource, actor))
    |> select_for(resource, pk)
  end

  defp egress_context, do: %{PiiResolution.egress_context_key() => true}

  defp query_opts(resource, actor),
    do: [actor: actor, authorize?: true, context: egress_context(), tenant: tenant(resource, actor)]

  # A resource with attribute multitenancy is read for the caller's organization: the vocabulary admits only a tenant
  # attribute that is `org_id`, and the tenant is the org the actor (or its key) belongs to.
  defp tenant(resource, actor) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :attribute, do: org_id(actor), else: nil
  end

  defp org_id(%{} = actor), do: Map.get(actor, :org_id) || actor |> Map.get(:api_key) |> key_org_id()
  defp org_id(_actor), do: nil

  defp key_org_id(%{} = key), do: Map.get(key, :org_id)
  defp key_org_id(_key), do: nil

  # The projection needs the shown attributes and the vault-routed ones (the seal resolves every vault-routed field of a
  # record, shown or not): vault-routed fields are not selected by default, so they are selected here.
  defp select_for(query, resource, pk) do
    names =
      [pk.name | Enum.map(Help.shown_attributes(resource), & &1.name)] ++
        Enum.map(Info.pii_attributes(resource), & &1.name)

    Ash.Query.ensure_selected(query, Enum.uniq(names))
  end

  # A query that already limits or offsets its rows (a preparation did it when the query was built) cannot be paged by
  # a keyset cursor without serving other rows than the JSON:API serves: it is refused, never widened.
  defp order_and_page(%Ash.Query{limit: existing, offset: offset}, _pk, _cursor, _limit)
       when not is_nil(existing) or (is_integer(offset) and offset > 0),
       do: {:error, :unpageable}

  defp order_and_page(query, pk, cursor, limit) do
    query = query |> Ash.Query.unset(:sort) |> Ash.Query.sort([{pk.name, :asc}])
    query = if cursor, do: Ash.Query.do_filter(query, [{pk.name, [greater_than: cursor]}]), else: query
    {:ok, Ash.Query.limit(query, limit + 1)}
  end

  # An action that paginates is read through its own pagination (a required page is refused without one, and the page
  # is never longer than its largest): one row more than the page, the cursor being the filter and the sort above.
  defp read_all(query, actor, spec, limit) do
    opts = [actor: actor, authorize?: true, domain: spec.domain, tenant: tenant(spec.resource, actor)]

    case Ash.read(query, opts ++ page_option(spec, limit)) do
      {:ok, %{results: rows}} -> {:ok, rows}
      other -> other
    end
  end

  defp page_option(%{action: %{pagination: %{}}}, limit), do: [page: [limit: limit + 1, count: false]]
  defp page_option(_spec, _limit), do: [page: false]

  defp read_one(query, actor, spec),
    do: Ash.read_one(query, actor: actor, authorize?: true, domain: spec.domain, page: false, tenant: tenant(spec.resource, actor))

  # `rows` holds up to `limit + 1` records: the extra one says there is more, and is not returned.
  defp page(rows, limit, pk, project_fun) do
    {shown, rest} = Enum.split(rows, limit)

    with {:ok, projected} <- project_fun.(shown) do
      next = if rest == [], do: nil, else: shown |> List.last() |> Map.fetch!(pk.name) |> to_string()
      {:ok, %{"data" => projected, "page" => %{"more" => rest != [], "next" => next}}}
    end
  end

  # --- cursor and id ---------------------------------------------------------------------------------------------

  defp cursor(nil, _pk), do: {:ok, nil}
  defp cursor(value, pk), do: cast_id(value, pk)

  defp cast_id(value, pk) do
    case Ash.Type.cast_input(pk.type, value, pk.constraints) do
      {:ok, nil} -> {:error, :invalid_argument}
      {:ok, id} -> {:ok, id}
      _ -> {:error, :invalid_argument}
    end
  end

  # --- projection ------------------------------------------------------------------------------------------------

  defp identifiers(records, resource) do
    {:ok, pk} = Schema.primary_key(resource)
    {:ok, Enum.map(records, &%{"id" => native(Map.get(&1, pk.name))})}
  end

  # `id` (the primary key) plus the shown attributes. Vault-routed values come only from the `:mcp` seal; every other
  # value goes through its attribute's Ash type to a JSON-safe value. A shown string that looks like a vault token is
  # replaced by the mask on its own (`Samen.AI.Mcp.Scrub`) and the event reported once for the page, value-free; the rest of
  # the page is served.
  defp project(records, resource, actor) do
    pii = Enum.map(Info.pii_attributes(resource), & &1.name)
    shown = Help.shown_attributes(resource)
    {:ok, pk} = Schema.primary_key(resource)

    with {:ok, payload} <- Chokepoint.seal(:mcp, [], actor: actor, bindings: [{records, resource}]) do
      sealed =
        if pii == [],
          do: List.duplicate(%{}, length(records)),
          else: payload.segments |> Enum.chunk_every(length(pii)) |> Enum.map(&Map.new(Enum.zip(pii, &1)))

      {rows, hits} =
        Enum.map_reduce(Enum.zip(records, sealed), 0, fn {record, sealed_row}, hits ->
          Enum.reduce(shown, {%{"id" => native(Map.get(record, pk.name))}, hits}, fn attr, {acc, hits} ->
            if Info.vault_routed?(resource, attr.name),
              do: {Map.put(acc, to_string(attr.name), Map.get(sealed_row, attr.name, @mask)), hits},
              else: put_clear(acc, hits, attr, Map.get(record, attr.name))
          end)
        end)

      if hits > 0, do: Failure.report(:mcp_vault_token_shown, nil, :token_shaped_value)
      {:ok, rows}
    end
  end

  defp put_clear(acc, hits, _attr, %Ash.NotLoaded{}), do: {acc, hits}
  defp put_clear(acc, hits, _attr, %Ash.ForbiddenField{}), do: {acc, hits}

  defp put_clear(acc, hits, attr, value) do
    {:ok, dumped} = Ash.Type.dump_to_embedded(attr.type, value, attr.constraints || [])
    {wire, found} = dumped |> native() |> Scrub.clear()
    {Map.put(acc, to_string(attr.name), wire), hits + found}
  end

  # A dumped value as plain JSON data. The vocabulary admits only types that dump to these; anything else raises
  # and the call answers `service_unavailable` (never reached for a published tool).
  defp native(%Samen.Masked{}), do: @mask
  defp native(%Ash.ForbiddenField{}), do: @mask
  defp native(value) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp native(value) when is_atom(value), do: Atom.to_string(value)
  defp native(%Date{} = v), do: Date.to_iso8601(v)
  defp native(%Time{} = v), do: Time.to_iso8601(v)
  defp native(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp native(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)
  defp native(%Decimal{} = v), do: Decimal.to_string(v)
  defp native(list) when is_list(list), do: Enum.map(list, &native/1)
  defp native(%_{} = struct), do: raise(ArgumentError, "unrenderable value #{inspect(struct.__struct__)}")
  defp native(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), native(v)} end)
  defp native(other), do: raise(ArgumentError, "unrenderable value #{inspect(other)}")

  # The assembled result passes the `:mcp` metadata scrub: a stray vault token or struct anywhere refuses it.
  defp seal(data, actor, help) do
    case Chokepoint.seal(:mcp, [], meta: %{payload: Scrub.belt(data)}) do
      {:ok, _sealed} -> {:ok, data}
      {:error, _} ->
        Failure.report(:mcp_seal_refused, nil, :scrub)
        failure(:generic, actor, help)
    end
  end

  # --- errors ----------------------------------------------------------------------------------------------------

  defp classify(%{class: :forbidden}, _spec), do: :forbidden

  defp classify(%{class: :invalid, errors: errors}, _spec) do
    cond do
      Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)) -> :not_found
      Enum.any?(errors, &(match?(%Ash.Error.Query.Required{}, &1) or match?(%Ash.Error.Changes.Required{}, &1))) -> :required
      true -> :invalid_argument
    end
  end

  defp classify(%{class: class} = error, _spec) when class in [:unknown, :framework] do
    Failure.report(:mcp_call, nil, error)
    :service_unavailable
  end

  defp classify(atom, _spec) when atom in [:not_found, :invalid_argument, :required], do: atom

  defp classify(other, _spec) do
    Failure.report(:mcp_call, nil, other)
    :service_unavailable
  end

  defp failure(code, actor, help) do
    code = if code == :forbidden and no_scopes?(actor), do: :key_has_no_scopes, else: code
    wire = Atom.to_string(code)
    {:error, %{"code" => wire, "hint" => ErrorHints.hint_text(wire, help), "help" => help}}
  end

  defp no_scopes?(%{api_key: %{} = key}), do: key |> Map.get(:scopes) |> then(&(not is_map(&1) or &1 == %{}))
  defp no_scopes?(_), do: false
end
