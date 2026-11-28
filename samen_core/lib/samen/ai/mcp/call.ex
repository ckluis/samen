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
  alias Samen.AI.Mcp.{Schema, Tools}
  alias Samen.Api.Help
  alias Samen.Api.Help.ErrorHints
  alias Samen.Api.PiiResolution
  alias Samen.Observability.Failure
  alias Samen.Pii.Info

  @mask Samen.Masked.mask()
  @default_help "/api/help"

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
          do: execute(actor, spec, args || %{}, help),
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

  @doc false
  # TEST-ONLY. The call without the help gate: the tool is found in the vocabulary and read under Ash's own
  # authorization alone. It exists so a test can prove that Ash's answer and help's answer agree for every routed
  # type (the parity guard); nothing in `run/5` reaches it, and a caller of `run/5` cannot choose it.
  @spec run_ash_alone_for_test(term(), module(), String.t(), term(), keyword()) :: {:ok, map()} | {:error, error()}
  def run_ash_alone_for_test(actor, router, name, args, opts \\ []) do
    help = Keyword.get(opts, :help, @default_help)

    case Tools.lookup(router, name) do
      {:ok, spec} -> execute(actor, spec, args || %{}, help)
      :not_found -> failure(:forbidden, actor, help)
      {:error, :unavailable} -> failure(:service_unavailable, actor, help)
    end
  rescue
    e ->
      Failure.report(:mcp_call, nil, e)
      failure(:service_unavailable, actor, Keyword.get(opts, :help, @default_help))
  end

  defp survey(actor, router), do: actor |> Help.allowed(router) |> Map.new(&{&1.type, &1.allowed})

  defp execute(actor, spec, args, help) do
    case Schema.validate(spec.input, args) do
      :ok -> read(actor, spec, args, help)
      {:error, reason} -> failure(reason, actor, help)
    end
  end

  # --- the read --------------------------------------------------------------------------------------------------

  defp read(actor, spec, args, help) do
    result =
      case spec.route.type do
        :index -> list(actor, spec, args)
        :get -> get(actor, spec, args)
        related when related in [:get_related, :relationship] -> related(actor, spec, args)
      end

    case result do
      {:ok, data} -> seal(data, actor, help)
      {:error, error} -> failure(classify(error, spec), actor, help)
    end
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

    dest
    |> Ash.Query.for_read(action, %{}, actor: actor, authorize?: true, context: egress_context())
    |> select_for(dest, pk)
    |> order_and_page(pk, cursor, limit)
  end

  defp read_page(actor, spec, args, pk, cursor, limit) do
    with {:ok, query} <- order_and_page(base_query(spec.resource, spec, actor, args), pk, cursor, limit) do
      read_all(query, actor, spec, limit)
    end
  end

  defp base_query(resource, spec, actor, args) do
    action_args = Map.take(args, Enum.map(spec.action.arguments, &to_string(&1.name)))
    {:ok, pk} = Schema.primary_key(resource)

    resource
    |> Ash.Query.for_read(spec.action.name, action_args, actor: actor, authorize?: true, context: egress_context())
    |> select_for(resource, pk)
  end

  defp egress_context, do: %{PiiResolution.egress_context_key() => true}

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
    case Ash.read(query, [actor: actor, authorize?: true, domain: spec.domain] ++ page_option(spec, limit)) do
      {:ok, %{results: rows}} -> {:ok, rows}
      other -> other
    end
  end

  defp page_option(%{action: %{pagination: %{}}}, limit), do: [page: [limit: limit + 1]]
  defp page_option(_spec, _limit), do: [page: false]

  defp read_one(query, actor, spec),
    do: Ash.read_one(query, actor: actor, authorize?: true, domain: spec.domain, page: false)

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
    {:ok, Enum.map(records, &%{"id" => to_wire(Map.get(&1, pk.name))})}
  end

  # `id` plus the shown attributes. Vault-routed values come only from the `:mcp` seal; every other value is a plain
  # JSON value or the call is refused.
  defp project(records, resource, actor) do
    pii = Enum.map(Info.pii_attributes(resource), & &1.name)
    shown = Help.shown_attributes(resource)

    with {:ok, payload} <- Chokepoint.seal(:mcp, [], actor: actor, bindings: [{records, resource}]) do
      sealed =
        if pii == [],
          do: List.duplicate(%{}, length(records)),
          else: payload.segments |> Enum.chunk_every(length(pii)) |> Enum.map(&Map.new(Enum.zip(pii, &1)))

      rows =
        for {record, sealed_row} <- Enum.zip(records, sealed) do
          Enum.reduce(shown, %{"id" => to_wire(Map.get(record, :id))}, fn attr, acc ->
            if Info.vault_routed?(resource, attr.name),
              do: Map.put(acc, to_string(attr.name), Map.get(sealed_row, attr.name, @mask)),
              else: put_clear(acc, attr.name, Map.get(record, attr.name))
          end)
        end

      {:ok, rows}
    end
  end

  defp put_clear(acc, _name, %Ash.NotLoaded{}), do: acc
  defp put_clear(acc, _name, %Ash.ForbiddenField{}), do: acc
  defp put_clear(acc, name, value), do: Map.put(acc, to_string(name), to_wire(value))

  defp to_wire(%Samen.Masked{}), do: @mask
  defp to_wire(%Ash.ForbiddenField{}), do: @mask
  defp to_wire(value) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp to_wire(value) when is_atom(value), do: Atom.to_string(value)
  defp to_wire(%Date{} = v), do: Date.to_iso8601(v)
  defp to_wire(%Time{} = v), do: Time.to_iso8601(v)
  defp to_wire(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp to_wire(%NaiveDateTime{} = v), do: NaiveDateTime.to_iso8601(v)
  defp to_wire(%Decimal{} = v), do: Decimal.to_string(v)
  defp to_wire(list) when is_list(list), do: Enum.map(list, &to_wire/1)
  defp to_wire(%_{} = struct), do: raise(ArgumentError, "unrenderable value #{inspect(struct.__struct__)}")
  defp to_wire(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), to_wire(v)} end)
  defp to_wire(other), do: raise(ArgumentError, "unrenderable value #{inspect(other)}")

  # The assembled result passes the `:mcp` metadata scrub: a stray vault token or struct anywhere refuses it.
  defp seal(data, actor, help) do
    case Chokepoint.seal(:mcp, [], meta: %{payload: data}) do
      {:ok, _sealed} -> {:ok, data}
      {:error, _} -> failure(:generic, actor, help)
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
