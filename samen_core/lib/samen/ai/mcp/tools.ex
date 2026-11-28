defmodule Samen.AI.Mcp.Tools do
  @moduledoc """
  The MCP tools of a router, generated from the same source `GET /api/help` describes: one tool per read route of
  each JSON:API resource the router serves.

  * `vocabulary/1` is router-wide and caller-independent. It names every read route as a tool, so a tool name is
    stable whoever asks. A tool name is `"<type>_<route type>"`, plus `"_<relationship>"` on a relationship route.
    Names that collide get `"_<action>"`; a name that is still not `^[a-z0-9_]{1,64}$` or unique is omitted, as is a
    route whose input is outside the closed type table (`Samen.AI.Mcp.Schema`). An omitted tool is reported once
    (`Samen.Observability.Failure`, `:mcp_unrepresentable_input`) and listed by `omitted/1`. A domain whose
    resources cannot be listed makes the vocabulary `{:error, :unavailable}`: the answer is an error, never a
    shorter list.
  * `list/3` is the vocabulary filtered by `Samen.Api.Help.allowed/2`, so a tool is listed exactly when `/api/help`
    lists its route for that caller. It reads no row.
  * `lookup/2` finds a tool by name in the vocabulary, whoever may use it.

  Write routes produce no tool. Only a `get`, `index`, related and relationship route that runs a read action does.
  """

  alias Samen.AI.Chokepoint
  alias Samen.AI.Mcp.Schema
  alias Samen.Api.Help
  alias Samen.Catalog.Meaning
  alias Samen.Observability.Failure
  alias Samen.Scope.ApiKey

  @json_api_info Module.concat(["AshJsonApi", "Resource", "Info"])
  @read_routes [:get, :index, :get_related, :relationship]
  @name_format ~r/\A[a-z0-9_]{1,64}\z/

  @typedoc "One tool of the vocabulary."
  @type spec :: %{
          name: String.t(),
          type: String.t(),
          resource: module(),
          domain: module(),
          route: map(),
          action: map(),
          input: map()
        }

  @doc "Every tool of `router`, whoever may use it, sorted by name."
  @spec vocabulary(module()) :: {:ok, [spec()]} | {:error, :unavailable}
  def vocabulary(router) do
    with {:ok, %{tools: tools}} <- build(router), do: {:ok, tools}
  end

  @doc "The names of the routes `vocabulary/1` left out because their input is not representable, sorted."
  @spec omitted(module()) :: {:ok, [String.t()]} | {:error, :unavailable}
  def omitted(router) do
    with {:ok, %{omitted: omitted}} <- build(router), do: {:ok, omitted}
  end

  @doc "The tool called `name`, or `:not_found`."
  @spec lookup(module(), String.t()) :: {:ok, spec()} | :not_found | {:error, :unavailable}
  def lookup(router, name) when is_binary(name) do
    with {:ok, tools} <- vocabulary(router) do
      case Enum.find(tools, &(&1.name == name)) do
        nil -> :not_found
        spec -> {:ok, spec}
      end
    end
  end

  def lookup(_router, _name), do: :not_found

  @doc """
  The tools `actor` may use, as the `tools/list` entries (`name`, `title`, `description`, `inputSchema`,
  `annotations`), sorted by name. The whole list passes the `:mcp` metadata scrub before it is returned.
  """
  @spec list(term(), module(), keyword()) :: {:ok, [map()]} | {:error, :unavailable | :pii_egress_refused}
  def list(actor, router, _opts \\ []) do
    with {:ok, tools} <- vocabulary(router) do
      allowed = actor |> Help.allowed(router) |> Map.new(&{&1.type, &1.allowed})

      entries =
        for spec <- tools, entry = allowed_entry(allowed, spec), entry != nil do
          describe(spec, entry)
        end

      with {:ok, _sealed} <- Chokepoint.seal(:mcp, [], meta: %{payload: entries}), do: {:ok, entries}
    end
  end

  @doc "Is `spec` one of the routes `/api/help` lists for `actor`? (`nil` when it is not, else the help entry.)"
  @spec allowed_entry(%{String.t() => [Help.allowed()]}, spec()) :: Help.allowed() | nil
  def allowed_entry(allowed, spec) do
    allowed |> Map.get(spec.type, []) |> Enum.find(&same_route?(&1.route, spec.route))
  end

  defp same_route?(a, b), do: a.type == b.type and a.route == b.route and a.relationship == b.relationship and a.action == b.action

  # --- the entry -------------------------------------------------------------------------------------------------

  defp describe(spec, entry) do
    meaning = Meaning.table(spec.resource)
    conditional = if entry.conditional, do: " Returns only the records this key may see.", else: ""

    %{
      "name" => spec.name,
      "title" => "#{meaning.label}: #{route_title(spec.route)}",
      "description" => String.trim("#{meaning.description || meaning.label <> "."} #{route_sentence(spec, meaning)}#{conditional}"),
      "inputSchema" => spec.input,
      "annotations" => %{
        "title" => "#{meaning.label}: #{route_title(spec.route)}",
        "readOnlyHint" => true,
        "destructiveHint" => false,
        "idempotentHint" => true,
        "openWorldHint" => false
      }
    }
  end

  defp route_title(%{type: :get}), do: "get one"
  defp route_title(%{type: :index}), do: "list"
  defp route_title(%{type: :get_related, relationship: rel}), do: "related #{rel}"
  defp route_title(%{type: :relationship, relationship: rel}), do: "#{rel} ids"

  defp route_sentence(%{route: %{type: :get}}, m), do: "Returns one #{m.label} record by id."
  defp route_sentence(%{route: %{type: :index}}, m), do: "Lists #{m.label} records, a page at a time."
  defp route_sentence(%{route: %{type: :get_related, relationship: rel}}, m), do: "Lists the #{rel} of one #{m.label} record, a page at a time."
  defp route_sentence(%{route: %{type: :relationship, relationship: rel}}, m), do: "Lists the ids of the #{rel} of one #{m.label} record, a page at a time."

  # --- the vocabulary --------------------------------------------------------------------------------------------

  defp build(router) do
    key = {__MODULE__, router, router.module_info(:md5)}

    case :persistent_term.get(key, nil) do
      nil ->
        with {:ok, built} <- compute(router) do
          :persistent_term.put(key, built)
          {:ok, built}
        end

      built ->
        {:ok, built}
    end
  rescue
    e ->
      Failure.report(:mcp_domain_resources, nil, e)
      {:error, :unavailable}
  end

  defp compute(router) do
    with {:ok, candidates} <- candidates(router) do
      {named, nameless} = candidates |> name_all() |> Enum.split_with(&(&1.name != nil))
      Enum.each(nameless, fn _ -> Failure.report(:mcp_tool_name, nil, :unusable_name) end)

      {tools, omitted} =
        Enum.reduce(named, {[], []}, fn cand, {tools, omitted} ->
          case Schema.input(cand.route, cand.action, resource: cand.resource) do
            {:ok, input} ->
              {[Map.put(cand, :input, input) | tools], omitted}

            :unrepresentable ->
              Failure.report(:mcp_unrepresentable_input, nil, :unrepresentable_input)
              {tools, [cand.name | omitted]}
          end
        end)

      {:ok, %{tools: Enum.sort_by(tools, & &1.name), omitted: Enum.sort(omitted)}}
    end
  end

  defp candidates(router) do
    Enum.reduce_while(router.domains(), {:ok, []}, fn domain, {:ok, acc} ->
      case domain_candidates(domain) do
        {:ok, found} -> {:cont, {:ok, acc ++ found}}
        {:error, :unavailable} = error -> {:halt, error}
      end
    end)
  end

  defp domain_candidates(domain) do
    found =
      for resource <- Ash.Domain.Info.resources(domain),
          type = ApiKey.json_api_type(resource),
          type != nil,
          route <- apply(@json_api_info, :routes, [resource]) || [],
          route.type in @read_routes,
          is_atom(route.action) and route.action != nil,
          %{type: :read} = action <- [Ash.Resource.Info.action(resource, route.action)] do
        %{type: type, resource: resource, domain: domain, route: route, action: action, name: nil}
      end

    {:ok, found}
  rescue
    e ->
      Failure.report(:mcp_domain_resources, nil, e)
      {:error, :unavailable}
  end

  # The base name, then `_<action>` for every member of a colliding group, then drop what is still not a unique,
  # well-formed name. Names are computed over the router's whole route set, never per caller.
  defp name_all(candidates) do
    candidates
    |> Enum.map(&Map.put(&1, :name, base_name(&1)))
    |> disambiguate()
    |> then(fn named ->
      counts = Enum.frequencies_by(named, & &1.name)
      Enum.map(named, fn c -> if counts[c.name] == 1 and c.name =~ @name_format, do: c, else: %{c | name: nil} end)
    end)
  end

  defp disambiguate(candidates) do
    counts = Enum.frequencies_by(candidates, & &1.name)

    Enum.map(candidates, fn c ->
      if counts[c.name] > 1, do: %{c | name: "#{c.name}_#{c.action.name}"}, else: c
    end)
  end

  defp base_name(%{type: type, route: %{type: route_type, relationship: rel}}) do
    base = "#{type}_#{route_type}"
    if rel, do: "#{base}_#{rel}", else: base
  end
end
