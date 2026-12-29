defmodule Samen.Api.OpenApi do
  @moduledoc """
  The OpenAPI 3.1 document of the JSON:API.

  It says what `/api/help` says, in the form programs read: the routes are those `Samen.Api.Help` lists, the fields those
  the serializer emits (`Samen.Api.Help.shown_attributes/1`: `show_fields`, so an operator field is in it only once it is
  switched on for the API), the names and descriptions come from the catalogue, and the types from the table the MCP tools
  use (`Samen.AI.Mcp.Schema`).

    * `for_caller/3` is the document of one key: only the routes it may use, and a protected field described as the key
      gets it. `GET /api/help/openapi.json` serves it (`Samen.Api.Help.Endpoint`). No tenant row is read.
    * `contract/2` is the document of the whole API, asked by nobody: every declared route, every protected field described
      as masked. An app commits it as `openapi.v1.json`; `mix samen.verify.openapi` fails when the file and the API differ.

  A protected (vault-routed) field carries `x-samen-pii: true` and `x-samen-delivery`: `clear`, `omitted_without_grant` or
  `masked`. It is never a required property, because a response may leave it out. A value whose type is outside the table
  is described by its Ash type (`x-samen-type`) with no schema: the document never guesses.
  """

  alias Samen.AI.Mcp.Schema
  alias Samen.Api.Help
  alias Samen.Scope.ApiKey

  @media_type "application/vnd.api+json"
  @default_prefix "/api/v1"
  # The input table bounds every string and list; a response has no such bound.
  @unbounded_string 1024
  @list_routes [:index, :get_related]
  @linkage_routes [:relationship, :post_to_relationship, :patch_relationship, :delete_from_relationship]

  @doc "The document of the routes `actor` may use. Options: `:prefix` (default `\"/api/v1\"`), `:version` (default `\"v1\"`)."
  @spec for_caller(term(), module(), keyword()) :: map()
  def for_caller(actor, router, opts \\ []) do
    entries = Help.allowed(actor, router)
    app_names = Help.app_names(router)
    build(entries, fn entry -> Help.field_entries(entry, actor, app_names) end, opts)
  end

  @doc "The document of every route `router` serves, with protected fields described as masked. Options as `for_caller/3`."
  @spec contract(module(), keyword()) :: map()
  def contract(router, opts \\ []) do
    app_names = Help.app_names(router)

    fields = fn entry ->
      for field <- Help.field_entries(entry, nil, app_names), do: if(field["pii"], do: Map.put(field, "delivery", "masked"), else: field)
    end

    router |> Help.declared() |> build(fields, opts)
  end

  @doc "The document as text: sorted keys, two-space indent, a final newline. Equal documents give equal bytes."
  @spec encode!(map()) :: String.t()
  def encode!(document), do: (document |> ordered() |> Jason.encode!(pretty: true)) <> "\n"

  defp ordered(%{} = map), do: map |> Enum.sort() |> Enum.map(fn {k, v} -> {k, ordered(v)} end) |> Jason.OrderedObject.new()
  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value

  # --- the document ----------------------------------------------------------------------------------------------

  defp build(entries, fields_of, opts) do
    prefix = Keyword.get(opts, :prefix, @default_prefix)
    types = MapSet.new(entries, & &1.type)

    %{
      "openapi" => "3.1.0",
      "info" => %{
        "title" => "JSON:API",
        "version" => Keyword.get(opts, :version, "v1"),
        "description" =>
          "Resources as JSON:API documents. Every request carries an API key. A field marked x-samen-pii holds protected " <>
            "personal data: a response leaves it out when the key may not read it."
      },
      "servers" => [%{"url" => prefix}],
      "security" => [%{"apiKey" => []}],
      "tags" => Enum.map(entries, &tag/1),
      "paths" => paths(entries, types),
      "components" => %{
        "securitySchemes" => %{"apiKey" => %{"type" => "http", "scheme" => "bearer"}},
        "schemas" => entries |> Enum.flat_map(&schemas(&1, fields_of.(&1))) |> Map.new() |> Map.merge(shared_schemas()),
        "responses" => error_responses()
      }
    }
  end

  defp tag(entry) do
    meaning = Samen.Catalog.Meaning.table(entry.resource)
    %{"name" => entry.type} |> present("description", meaning.description) |> present("x-samen-label", meaning.label)
  end

  defp paths(entries, types) do
    operations = for entry <- entries, allowed <- entry.allowed, do: {path(allowed.route), allowed.route.method, operation(entry, allowed, types)}

    Enum.reduce(operations, %{}, fn {path, method, operation}, acc ->
      Map.update(acc, path, %{to_string(method) => operation}, &Map.put_new(&1, to_string(method), operation))
    end)
  end

  defp path(route), do: Regex.replace(~r/:([a-zA-Z_]+)/, route.route, "{\\1}")

  defp operation(entry, %{route: route, action: action} = allowed, types) do
    %{
      "operationId" => operation_id(route),
      "tags" => [entry.type],
      "parameters" => parameters(entry.resource, route, action),
      "responses" => responses(entry, route, types)
    }
    |> present("description", route.description || action.description)
    |> present("requestBody", request_body(entry, route, action))
    |> present("x-samen-scope", scope(allowed.parts))
    |> then(&if(allowed.conditional, do: Map.put(&1, "x-samen-conditional", true), else: &1))
  end

  # Unique because a method and a path are.
  defp operation_id(route) do
    [to_string(route.method) | String.split(route.route, "/", trim: true)]
    |> Enum.map_join("_", &(&1 |> String.replace(":", "by_") |> String.replace(~r/[^a-zA-Z0-9_]/, "_")))
  end

  defp scope([]), do: nil

  defp scope(parts) do
    for {resource, classes} <- Enum.uniq(parts), reduce: %{} do
      acc ->
        %{scope: scope} = ApiKey.grant_for(Help.family(resource), ApiKey.json_api_type(resource), classes)
        Map.merge(acc, scope, fn _name, a, b -> Enum.sort(Enum.uniq(a ++ b)) end)
    end
  end

  # --- parameters ------------------------------------------------------------------------------------------------

  defp parameters(resource, route, action) do
    path_names = Regex.scan(~r/:([a-zA-Z_]+)/, route.route, capture: :all_but_first) |> List.flatten()

    path = for name <- path_names, do: %{"name" => name, "in" => "path", "required" => true, "schema" => path_schema(resource, action, name)}
    path ++ arguments(action, path_names) ++ paging(route, action) ++ sorting(resource, route)
  end

  defp path_schema(resource, action, name) do
    argument = Enum.find(action.arguments, &(to_string(&1.name) == name))
    attribute = Enum.find(Ash.Resource.Info.attributes(resource), &(to_string(&1.name) == name))

    case argument || attribute do
      nil -> %{"type" => "string"}
      %{type: type, constraints: constraints} -> value(type, constraints)
    end
  end

  # The arguments of a read travel in the query string; those of a write are in its body.
  defp arguments(%{type: :read} = action, path_names) do
    for argument <- Enum.sort_by(action.arguments, &to_string(&1.name)), argument.public?, to_string(argument.name) not in path_names do
      %{"name" => to_string(argument.name), "in" => "query", "required" => not argument.allow_nil?, "schema" => value(argument.type, argument.constraints)}
      |> present("description", argument.description)
    end
  end

  defp arguments(_action, _path_names), do: []

  defp paging(%{type: type}, %{type: :read, pagination: %{} = pagination}) when type in @list_routes do
    max = Map.get(pagination, :max_page_size)
    limit = %{"type" => "integer", "minimum" => 1} |> present("maximum", max) |> present("default", Map.get(pagination, :default_limit))

    [%{"name" => "page[limit]", "in" => "query", "required" => false, "schema" => limit}] ++
      if(Map.get(pagination, :keyset?),
        do: for(name <- ["page[after]", "page[before]"], do: %{"name" => name, "in" => "query", "required" => false, "schema" => %{"type" => "string"}}),
        else: []
      )
  end

  defp paging(_route, _action), do: []

  # A protected field is no sort key, whatever its attribute says.
  defp sorting(resource, %{type: type, derive_sort?: true}) when type in @list_routes do
    names =
      for attribute <- Help.shown_attributes(resource), attribute.sortable?, not Samen.Pii.Info.vault_routed?(resource, attribute.name) do
        to_string(attribute.name)
      end

    if names == [],
      do: [],
      else: [
        %{
          "name" => "sort",
          "in" => "query",
          "required" => false,
          "description" => "Comma-separated fields; a leading - reverses the order. Fields: #{Enum.join(names, ", ")}.",
          "schema" => %{"type" => "string"}
        }
      ]
  end

  defp sorting(_resource, _route), do: []

  # --- bodies ----------------------------------------------------------------------------------------------------

  defp request_body(_entry, %{type: type}, _action) when type in [:post_to_relationship, :patch_relationship, :delete_from_relationship],
    do: %{"required" => true, "content" => content(%{"$ref" => "#/components/schemas/samen.Linkage"})}

  defp request_body(entry, route, %{type: type} = action) when type in [:create, :update] do
    {properties, required} = input(entry.resource, route, action)
    attributes = %{"type" => "object", "properties" => properties, "additionalProperties" => false} |> present("required", required)

    data =
      %{"type" => "object", "properties" => %{"type" => %{"const" => entry.type}, "attributes" => attributes}, "required" => ["type"]}
      |> then(&if(type == :update, do: put_in(&1, ["properties", "id"], %{"type" => "string"}), else: &1))

    %{"required" => true, "content" => content(%{"type" => "object", "properties" => %{"data" => data}, "required" => ["data"]})}
  end

  defp request_body(_entry, _route, _action), do: nil

  defp input(resource, route, action) do
    skipped = Enum.map(route.relationship_arguments || [], fn argument -> if is_tuple(argument), do: elem(argument, 1), else: argument end)
    arguments = Enum.filter(action.arguments, &(&1.public? and &1.name not in skipped))
    argument_names = Enum.map(arguments, & &1.name)
    hidden = hidden_operator_fields(resource)
    accepted = for name <- action.accept || [], name not in argument_names, name not in hidden, do: Ash.Resource.Info.attribute(resource, name)

    properties =
      for field <- arguments ++ accepted, into: %{} do
        {to_string(field.name), field |> input_schema(resource) |> present("description", field.description)}
      end

    required = Enum.filter(arguments, &(not &1.allow_nil?)) ++ Enum.filter(accepted, &required_input?(&1, action))
    {properties, required |> Enum.map(&to_string(&1.name)) |> Enum.sort()}
  end

  # A write accepts every operator field; the document names one only when it is switched on for the API, as a response does.
  defp hidden_operator_fields(resource) do
    shown = resource |> Help.shown_attributes() |> Enum.map(& &1.name)
    for field <- Samen.Info.operator_fields(resource), field.name not in shown, do: field.name
  end

  defp input_schema(field, resource) do
    if Samen.Pii.Info.vault_routed?(resource, field.name),
      do: %{"type" => "string", "x-samen-pii" => true},
      else: value(field.type, field.constraints)
  end

  defp required_input?(attribute, action), do: attribute.name in (Map.get(action, :require_attributes) || []) or never_empty?(attribute, action)

  defp never_empty?(attribute, %{type: :create} = action),
    do: not attribute.allow_nil? and is_nil(attribute.default) and attribute.name not in (action.allow_nil_input || [])

  defp never_empty?(_attribute, _action), do: false

  # --- responses -------------------------------------------------------------------------------------------------

  defp responses(entry, route, types) do
    {status, response} = success(entry, route, types)

    ["400", "403", "404", "503"]
    |> Map.new(&{&1, %{"$ref" => "#/components/responses/#{&1}"}})
    |> Map.put(status, response)
  end

  defp success(_entry, %{type: type}, _types) when type in @linkage_routes,
    do: {"200", %{"description" => "The identifiers of the related records.", "content" => content(%{"$ref" => "#/components/schemas/samen.Linkage"})}}

  defp success(entry, %{type: type} = route, types) do
    record = record_ref(entry, route, types)

    cond do
      type in @list_routes -> {"200", document("A page of records.", %{"type" => "array", "items" => record})}
      type == :post -> {"201", document("The new record.", record)}
      type == :route -> {"200", %{"description" => "The result of the action."}}
      true -> {"200", document("The record.", record)}
    end
  end

  defp record_ref(entry, %{relationship: name}, types) when not is_nil(name) do
    type = entry.resource |> Ash.Resource.Info.relationship(name) |> Map.fetch!(:destination) |> ApiKey.json_api_type()
    if MapSet.member?(types, type), do: ref(type), else: %{"type" => "object"}
  end

  defp record_ref(entry, _route, _types), do: ref(entry.type)

  defp ref(type), do: %{"$ref" => "#/components/schemas/#{type}"}

  defp document(description, data) do
    schema = %{"type" => "object", "properties" => %{"data" => data, "links" => %{"type" => "object"}, "meta" => %{"type" => "object"}}, "required" => ["data"]}
    %{"description" => description, "content" => content(schema)}
  end

  defp content(schema), do: %{@media_type => %{"schema" => schema}}

  # --- schemas ---------------------------------------------------------------------------------------------------

  defp schemas(entry, fields) do
    attributes = Map.new(fields, fn field -> {field["name"], field_schema(entry.resource, field)} end)

    [
      {entry.type,
       %{
         "type" => "object",
         "properties" => %{
           "type" => %{"const" => entry.type},
           "id" => %{"type" => "string"},
           "attributes" => %{"type" => "object", "properties" => Map.delete(attributes, "id")}
         },
         "required" => ["type", "id"]
       }}
    ]
  end

  defp field_schema(resource, %{"pii" => true} = field) do
    %{"type" => ["string", "null"], "x-samen-pii" => true, "x-samen-delivery" => field["delivery"]}
    |> meaning(field)
    |> Map.update("description", delivery_note(field["delivery"]), &(&1 <> " " <> delivery_note(field["delivery"])))
    |> then(&if(list?(resource, field), do: Map.put(&1, "type", ["array", "string", "null"]), else: &1))
  end

  defp field_schema(resource, field) do
    attribute = Ash.Resource.Info.attribute(resource, String.to_existing_atom(field["name"]))
    attribute.type |> value(attribute.constraints) |> nullable(attribute.allow_nil?) |> meaning(field)
  end

  defp list?(resource, field), do: match?({:array, _}, Ash.Resource.Info.attribute(resource, String.to_existing_atom(field["name"])).type)

  defp delivery_note("clear"), do: "Protected personal data; this key reads it."
  defp delivery_note(_withheld), do: "Protected personal data: masked. A response leaves it out unless the key may read it."

  defp meaning(schema, field) do
    schema |> present("title", field["label"]) |> present("description", field["description"]) |> present("x-samen-units", field["units"])
  end

  defp nullable(%{"type" => type, "enum" => values} = schema, true) when is_binary(type),
    do: %{schema | "type" => [type, "null"], "enum" => values ++ [nil]}

  defp nullable(%{"type" => type} = schema, true) when is_binary(type), do: %{schema | "type" => [type, "null"]}
  defp nullable(schema, _allow_nil?), do: schema

  defp value(type, constraints) do
    constraints = constraints || []

    case Schema.value_schema(type, constraints) do
      {:ok, schema} -> unbound(schema)
      :error -> %{"x-samen-type" => type |> inspect() |> String.trim_leading("Elixir.")}
    end
  end

  defp unbound(schema) do
    schema
    |> Map.reject(fn {key, value} -> key == "maxItems" or (key == "maxLength" and value == @unbounded_string) end)
    |> then(&if(is_map(&1["items"]), do: Map.update!(&1, "items", fn items -> unbound(items) end), else: &1))
  end

  defp shared_schemas do
    identifier = %{"type" => "object", "properties" => %{"type" => %{"type" => "string"}, "id" => %{"type" => "string"}}, "required" => ["type", "id"]}

    %{
      "samen.Linkage" => %{
        "type" => "object",
        "properties" => %{"data" => %{"oneOf" => [identifier, %{"type" => "array", "items" => identifier}, %{"type" => "null"}]}},
        "required" => ["data"]
      },
      "samen.Errors" => %{
        "type" => "object",
        "properties" => %{
          "errors" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => Map.new(~w(id status code title detail), &{&1, %{"type" => "string"}})
            }
          }
        },
        "required" => ["errors"]
      }
    }
  end

  defp error_responses do
    for {status, description} <- [
          {"400", "The request is not one this route takes (invalid_sort, invalid_filter, page_refused)."},
          {"403", "No valid API key, or a key that may not do this."},
          {"404", "No such record for this key."},
          {"503", "The key could not be checked; try again after Retry-After."}
        ],
        into: %{},
        do: {status, %{"description" => description, "content" => content(%{"$ref" => "#/components/schemas/samen.Errors"})}}
  end

  defp present(map, _key, empty) when empty in [nil, "", []], do: map
  defp present(map, key, value), do: Map.put(map, key, value)
end
