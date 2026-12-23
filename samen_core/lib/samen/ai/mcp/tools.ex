defmodule Samen.AI.Mcp.Tools do
  @moduledoc """
  The MCP tools of a router, generated from the same source `GET /api/help` describes: one tool per read route of
  each JSON:API resource the router serves.

  * `vocabulary/1` is router-wide and caller-independent. It names every read route as a tool, so a tool name is
    stable whoever asks. A tool name is `"<type>_<route type>"`, plus `"_<relationship>"` on a relationship route.
    Names that collide get `"_<action>"`; a name that is still not `^[a-z0-9_]{1,64}$` or unique is omitted, as is a
    route whose input is outside the closed type table (`Samen.AI.Mcp.Schema`) and a related route whose destination
    help can never describe (not served over the JSON:API, or no read action). An omitted tool is reported once
    (`Samen.Observability.Failure`, `:mcp_unrepresentable_input`, or `:mcp_tool_name` for a name) and listed with its
    reason by `omitted/1`. A domain whose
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

  @typedoc "Whose routes: a host's `AshJsonApi.Router`, or a list of domains."
  @type source :: module() | [module()]

  @doc "Every tool of `router`, whoever may use it, sorted by name. A list of domains is read as a router over them."
  @spec vocabulary(source()) :: {:ok, [spec()]} | {:error, :unavailable}
  def vocabulary(router) do
    with {:ok, %{tools: tools}} <- build(router), do: {:ok, tools}
  end

  @doc """
  The routes `vocabulary/1` left out, each as `%{name: name, reason: reason}`, sorted by name. The name is the one the
  tool would have had. `reason` is one of `:name` (not a usable, unique tool name), `:destination` (a related route
  whose destination is not served over the JSON:API or has no read action), `:primary_key`, `:argument_type`,
  `:argument_name` (an argument named `id`, `limit` or `after`), `:tenancy` (a tenant other than the organization),
  `:internal` (a resource declared `internal: true`, or a relationship to one),
  `:attribute_type` (a shown attribute no JSON value
  comes from), `:attribute_name` (a shown attribute named `id` that is not the key), `:page_shape` (a read that limits or offsets its own
  rows, or has no page to serve), `:path`.
  """
  @type omission :: %{name: String.t(), reason: atom()}
  @spec omitted(source()) :: {:ok, [omission()]} | {:error, :unavailable}
  def omitted(router) do
    with {:ok, %{omitted: omitted}} <- build(router), do: {:ok, omitted}
  end

  @doc "The tool called `name`, or `:not_found`."
  @spec lookup(source(), String.t()) :: {:ok, spec()} | :not_found | {:error, :unavailable}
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
      allowed = actor |> Help.allowed(router) |> allowed_index()

      entries =
        for spec <- tools, entry = allowed_entry(allowed, spec), entry != nil do
          describe(spec, entry)
        end

      with {:ok, _sealed} <- Chokepoint.seal(:mcp, [], meta: %{payload: entries}), do: {:ok, entries}
    end
  end

  @doc "The allowed routes of `Samen.Api.Help.allowed/2` by `{type, resource}`: two resources that share a JSON:API type are two keys."
  @spec allowed_index([%{type: String.t(), resource: module(), allowed: [Help.allowed()]}]) :: %{{String.t(), module()} => [Help.allowed()]}
  def allowed_index(entries), do: Map.new(entries, &{{&1.type, &1.resource}, &1.allowed})

  @doc "Is `spec` one of the routes `/api/help` lists for `actor`, for the same type AND resource? (`nil` when it is not, else the help entry.)"
  @spec allowed_entry(%{{String.t(), module()} => [Help.allowed()]}, spec()) :: Help.allowed() | nil
  def allowed_entry(allowed, spec) do
    allowed |> Map.get({spec.type, spec.resource}, []) |> Enum.find(&same_route?(&1.route, spec.route))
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

  # One cached term per router, keyed by a fingerprint of everything the vocabulary is computed from: the router, its
  # domains, their resources (routes, actions, attributes) and the destinations of their relationships, by module
  # checksum. A recompiled resource changes the fingerprint, so the term is recomputed and REPLACES the old one.
  defp build(router) do
    key = {__MODULE__, router}
    fingerprint = fingerprint(router)

    case {fingerprint, :persistent_term.get(key, nil)} do
      {:unfingerprintable, _} ->
        # nothing says what this term was computed from, so it is never kept: the next call computes it again
        compute(router)

      {_, {^fingerprint, built}} ->
        {:ok, built}

      _stale_or_missing ->
        with {:ok, built} <- compute(router) do
          :persistent_term.put(key, {fingerprint, built})
          {:ok, built}
        end
    end
  rescue
    e ->
      Failure.report(:mcp_domain_resources, nil, e)
      {:error, :unavailable}
  end

  defp fingerprint(router) do
    domains = domains(router)
    resources = Enum.flat_map(domains, &Ash.Domain.Info.resources/1)

    destinations =
      for resource <- resources, rel <- Ash.Resource.Info.public_relationships(resource), do: rel.destination

    modules = Enum.uniq(List.wrap(router) ++ domains ++ resources ++ destinations)
    :erlang.md5(:erlang.term_to_binary(for m <- modules, do: {m, m.module_info(:md5)}))
  rescue
    # a router whose domains cannot be listed has no fingerprint: the vocabulary is computed, and reports it
    e ->
      Failure.report(:mcp_fingerprint, nil, e)
      :unfingerprintable
  end

  defp domains(domains) when is_list(domains), do: domains
  defp domains(router), do: router.domains()

  defp compute(router) do
    with {:ok, candidates} <- candidates(router) do
      {tools, omitted} =
        candidates
        |> name_all()
        |> Enum.reduce({[], []}, fn cand, {tools, omitted} ->
          case representable(cand) do
            {:ok, input} ->
              {[Map.put(cand, :input, input) | tools], omitted}

            {:error, reason} ->
              report_omitted(reason)
              {tools, [%{name: cand.attempt, reason: reason} | omitted]}
          end
        end)

      {:ok, %{tools: Enum.sort_by(tools, & &1.name), omitted: omitted |> Enum.uniq() |> Enum.sort_by(&{&1.name, &1.reason})}}
    end
  end

  defp report_omitted(:name), do: Failure.report(:mcp_tool_name, nil, :name)
  defp report_omitted(reason), do: Failure.report(:mcp_unrepresentable_input, nil, reason)

  # A route is a tool only if it has a usable name, help can ever list it (its destination is served over the JSON:API
  # and has a read action) and its input is inside the closed type table.
  defp representable(%{name: nil}), do: {:error, :name}

  defp representable(cand) do
    with :ok <- destination(cand),
         :ok <- exposed(cand),
         :ok <- tenancy(cand),
         :ok <- page_shape(cand),
         :ok <- projectable(cand),
         do: Schema.input(cand.route, cand.action, resource: cand.resource)
  end

  # The same conditions `Samen.Api.Help` asks of a route that names a relationship: a tool for a route help can never
  # list for any caller must not exist.
  defp destination(%{route: %{relationship: nil}}), do: :ok

  defp destination(%{resource: resource, route: %{relationship: name}}) do
    with %{destination: dest} = rel <- Ash.Resource.Info.public_relationship(resource, name),
         true <- ApiKey.json_api_type(dest) != nil,
         %{type: :read} <- relationship_read(rel, dest) do
      :ok
    else
      _ -> {:error, :destination}
    end
  end

  # A framework-internal resource (`internal: true`: kernel-written, admin-read) is never a tool, nor is a relationship to
  # one, whatever the host routes.
  defp exposed(%{resource: resource} = cand) do
    resources = if cand.route.relationship, do: [resource, destination_resource(cand)], else: [resource]
    if Enum.any?(resources, &Samen.Info.internal?/1), do: {:error, :internal}, else: :ok
  end

  # A multitenant resource is read for the caller's organization (Call passes the actor's org as the tenant), so only
  # attribute multitenancy on `org_id` is representable; any other tenant (another attribute, a context) has no value
  # to pass.
  defp tenancy(%{resource: resource, route: %{relationship: name}}) do
    resources = if name, do: [resource, Ash.Resource.Info.public_relationship(resource, name).destination], else: [resource]
    if Enum.all?(resources, &org_tenancy?/1), do: :ok, else: {:error, :tenancy}
  end

  defp org_tenancy?(resource) do
    case Ash.Resource.Info.multitenancy_strategy(resource) do
      nil -> true
      :attribute -> Ash.Resource.Info.multitenancy_attribute(resource) == :org_id
      _context -> false
    end
  end

  # Every row the tool returns must be representable: the resource it reads (`:rows`), or for a related route the
  # destination's rows, and for a relationship route the destination's identifiers.
  defp projectable(%{route: %{type: :relationship}} = cand), do: cand |> destination_resource() |> Schema.projectable(:ids)
  defp projectable(%{route: %{type: :get_related}} = cand), do: cand |> destination_resource() |> Schema.projectable(:rows)
  defp projectable(cand), do: Schema.projectable(cand.resource, :rows)

  defp destination_resource(%{resource: resource, route: %{relationship: name}}),
    do: Ash.Resource.Info.public_relationship(resource, name).destination

  # A read that limits or offsets its own rows (a preparation, a `build(limit: …)`) cannot be paged by a keyset cursor
  # without serving other rows than the JSON:API serves: such a tool is not representable. The probe builds the query
  # exactly as a call does, without an actor, so a limit that only shows with one is met by the call itself.
  defp page_shape(%{route: route} = cand) do
    reads = [{cand.resource, cand.action.name}] ++ destination_read(cand)
    if route.type in [:index, :get_related, :relationship] and Enum.any?(reads, &limits_itself?/1), do: {:error, :page_shape}, else: :ok
  end

  defp destination_read(%{route: %{relationship: nil}}), do: []

  defp destination_read(%{resource: resource, route: %{relationship: name}}) do
    %{destination: dest} = rel = Ash.Resource.Info.public_relationship(resource, name)
    [{dest, relationship_read(rel, dest).name}]
  end

  defp limits_itself?({resource, action}) do
    query = Ash.Query.for_read(resource, action, %{})
    limit = Map.get(query, :limit)
    offset = Map.get(query, :offset)
    is_integer(limit) or (is_integer(offset) and offset > 0)
  rescue
    # a read whose query cannot even be built without its arguments cannot be shown to page safely: not a tool
    e ->
      Failure.report(:mcp_page_probe, nil, e)
      true
  end

  defp relationship_read(%{read_action: nil}, dest), do: Ash.Resource.Info.primary_action(dest, :read)
  defp relationship_read(%{read_action: name}, dest), do: Ash.Resource.Info.action(dest, name)

  defp candidates(router) do
    Enum.reduce_while(domains(router), {:ok, []}, fn domain, {:ok, acc} ->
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
    |> Enum.map(&Map.put(&1, :attempt, &1.name))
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
