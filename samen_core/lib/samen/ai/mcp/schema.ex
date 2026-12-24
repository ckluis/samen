defmodule Samen.AI.Mcp.Schema do
  @moduledoc """
  The input schema of a generated MCP tool, derived from the route and the Ash action it runs.

  The type table is closed. A type outside it makes the tool `:unrepresentable`: the tool is omitted and reported
  (`Samen.AI.Mcp.Tools`), never published with a guessed schema.

  | Ash type | JSON Schema |
  |---|---|
  | string, ci_string | `string` (`maxLength` from a `max_length` constraint, else 1024) |
  | uuid, uuid_v7 | `string`, `format: uuid` |
  | integer | `integer` (`minimum` / `maximum` from constraints) |
  | float | `number` |
  | decimal | `string` (`maxLength` 1024) |
  | boolean | `boolean` |
  | date | `string`, `format: date` |
  | datetime types | `string`, `format: date-time` |
  | time | `string`, `format: time` |
  | atom with `one_of`, `Ash.Type.Enum` | `string`, `enum` |
  | `{:array, t}` | `array` of `t` (`maxItems` 100) |

  The object it describes has `additionalProperties: false`: `id` (a `get` or relationship route), the public
  arguments of the read action (required when the argument is not nullable), and for a list `limit` and `after`.
  `validate/2` checks a call's arguments against it: a key the schema does not name, a missing required key and a
  value of the wrong JSON type are refused before anything is read.
  """

  @default_limit 50
  @max_limit 200
  @default_max_length 1024
  @default_max_items 100
  @max_cursor_length 255
  @list_routes [:index, :get_related, :relationship]
  @id_routes [:get, :get_related, :relationship]

  @doc "The route types whose input carries `id`."
  @spec id_route?(atom()) :: boolean()
  def id_route?(route_type), do: route_type in @id_routes

  @doc "The route types whose input carries `limit` and `after`."
  @spec list_route?(atom()) :: boolean()
  def list_route?(route_type), do: route_type in @list_routes

  @doc """
  The default and the largest page of a read action: its own pagination bounds, else 50 and 200. A read the action
  paginates asks Ash for one row more than the page (the extra row says there is more), and Ash never serves a page
  longer than the action's `max_page_size`, so the largest page is one less than it.
  """
  @spec page_bounds(map()) :: {non_neg_integer(), non_neg_integer()}
  def page_bounds(%{pagination: %{} = pagination}) do
    max =
      case positive(Map.get(pagination, :max_page_size)) do
        nil -> @max_limit
        size -> size - 1
      end

    {min(positive(Map.get(pagination, :default_limit)) || @default_limit, max), max}
  end

  def page_bounds(_action), do: {@default_limit, @max_limit}

  @doc """
  The input schema of `route` running `action` on `opts[:resource]`, or `{:error, reason}` when any piece of it is
  outside the type table: `:primary_key` (a composite key, or a key type the table does not know), `:argument_type`
  (an argument of a type the table does not know), `:argument_name` (an argument named like a property the tool
  adds itself: `id`, `limit`, `after`), `:page_shape` (no page can be served) or `:path` (a path parameter other than `:id`).
  """
  @spec input(map(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def input(route, action, opts) do
    resource = Keyword.fetch!(opts, :resource)

    with :ok <- path_ok(route),
         {:ok, pk} <- key_property(resource),
         :ok <- page_ok(route.type, action),
         {:ok, arg_props, arg_required} <- arguments(action, route.type),
         {:ok, id_props} <- id_property(route.type, pk) do
      props =
        arg_props
        |> Map.merge(id_props)
        |> Map.merge(page_properties(route.type, action))

      required = Enum.sort(arg_required ++ if(id_route?(route.type), do: ["id"], else: []))

      schema = %{"type" => "object", "properties" => props, "additionalProperties" => false}
      {:ok, if(required == [], do: schema, else: Map.put(schema, "required", required))}
    end
  end

  @doc """
  Can a row of `resource` be put on the wire? `:rows` is a record projected to `id` plus its shown attributes
  (`Samen.Api.Help.shown_attributes/1`): every shown attribute that is not vault-routed must have a type a JSON value
  comes from (the input type table, or any atom), and none may be named `id` unless it is the primary key. `:ids` is the
  identifiers of a relationship route: the primary key alone. `{:error, reason}`: `:attribute_type`,
  `:attribute_name` or `:primary_key`.
  """
  @spec projectable(module(), :rows | :ids) :: :ok | {:error, :attribute_type | :attribute_name | :primary_key}
  def projectable(resource, mode) do
    with {:ok, _pk} <- key_property(resource), do: shown_ok(resource, mode)
  end

  defp shown_ok(_resource, :ids), do: :ok

  defp shown_ok(resource, :rows) do
    {:ok, pk} = primary_key(resource)

    shown =
      resource |> Samen.Api.Help.shown_attributes() |> Enum.reject(&Samen.Pii.Info.vault_routed?(resource, &1.name))

    cond do
      Enum.any?(shown, &(&1.name == :id and pk.name != :id)) -> {:error, :attribute_name}
      Enum.all?(shown, &wire_type?(&1.type, &1.constraints || [])) -> :ok
      true -> {:error, :attribute_type}
    end
  end

  defp wire_type?(type, constraints) do
    Ash.Type.get_type(type) == Ash.Type.Atom or match?({:ok, _}, type_schema(type, constraints))
  end

  @doc "The single primary key attribute of `resource`, or `:error` (a composite key has no one cursor)."
  @spec primary_key(module()) :: {:ok, struct()} | :error
  def primary_key(resource) do
    case Ash.Resource.Info.primary_key(resource) do
      [name] -> {:ok, Ash.Resource.Info.attribute(resource, name)}
      _ -> :error
    end
  end

  # A page of at most `max_page_size - 1` rows: an action whose largest page is 1 has no page to serve.
  defp page_ok(route_type, action) do
    if list_route?(route_type) and elem(page_bounds(action), 1) < 1, do: {:error, :page_shape}, else: :ok
  end

  defp key_property(resource) do
    with {:ok, pk} <- primary_key(resource), {:ok, _} <- type_schema(pk.type, pk.constraints) do
      {:ok, pk}
    else
      _ -> {:error, :primary_key}
    end
  end

  @doc "Check `args` against a schema `input/3` built: `:ok`, `{:error, :required}` or `{:error, :invalid_argument}`."
  @spec validate(map(), term()) :: :ok | {:error, :required | :invalid_argument}
  def validate(schema, args) when is_map(args) do
    props = Map.fetch!(schema, "properties")
    required = Map.get(schema, "required", [])

    cond do
      not Enum.all?(Map.keys(args), &(is_binary(&1) and is_map_key(props, &1))) -> {:error, :invalid_argument}
      Enum.any?(required, &(not is_map_key(args, &1) or is_nil(Map.get(args, &1)))) -> {:error, :required}
      Enum.all?(args, fn {key, value} -> value_ok?(Map.fetch!(props, key), value) end) -> :ok
      true -> {:error, :invalid_argument}
    end
  end

  def validate(_schema, _args), do: {:error, :invalid_argument}

  # --- pieces ----------------------------------------------------------------------------------------------------

  # A route path is `/segment/.../:id`: the only parameter is `:id`, and only a `get` or relationship route has it.
  defp path_ok(route) do
    params = route.route |> String.split("/", trim: true) |> Enum.filter(&String.starts_with?(&1, ":"))

    case {id_route?(route.type), params} do
      {true, [":id"]} -> :ok
      {false, []} -> :ok
      _ -> {:error, :path}
    end
  end

  defp id_property(route_type, pk) do
    if id_route?(route_type) do
      with {:ok, schema} <- type_schema(pk.type, pk.constraints) do
        {:ok, %{"id" => Map.put(schema, "description", "The id of the record.")}}
      else
        _ -> {:error, :primary_key}
      end
    else
      {:ok, %{}}
    end
  end

  defp page_properties(route_type, action) do
    if list_route?(route_type) do
      {default, max} = page_bounds(action)

      %{
        "limit" => %{
          "type" => "integer",
          "minimum" => 1,
          "maximum" => max,
          "default" => default,
          "description" => "How many records to return, at most."
        },
        "after" => %{
          "type" => "string",
          "maxLength" => @max_cursor_length,
          "description" => "The `next` value of the previous page; omit it for the first page."
        }
      }
    else
      %{}
    end
  end

  defp arguments(action, route_type) do
    args = action |> Map.get(:arguments, []) |> Enum.filter(& &1.public?)
    reserved = reserved_names(route_type)

    Enum.reduce_while(args, {:ok, %{}, []}, fn arg, {:ok, props, required} ->
      with false <- to_string(arg.name) in reserved,
           {:ok, schema} <- type_schema(arg.type, arg.constraints || []) do
        schema = if arg.description, do: Map.put(schema, "description", arg.description), else: schema
        required = if arg.allow_nil?, do: required, else: [to_string(arg.name) | required]
        {:cont, {:ok, Map.put(props, to_string(arg.name), schema), required}}
      else
        true -> {:halt, {:error, :argument_name}}
        _ -> {:halt, {:error, :argument_type}}
      end
    end)
  end

  # The properties a tool adds itself: an argument of the action with one of these names would be replaced by it.
  defp reserved_names(route_type) do
    if(id_route?(route_type), do: ["id"], else: []) ++ if(list_route?(route_type), do: ["limit", "after"], else: [])
  end

  @doc "The JSON Schema of a value of `type`, or `:error` for a type outside the table. The OpenAPI document uses the same table."
  @spec value_schema(term(), keyword()) :: {:ok, map()} | :error
  def value_schema(type, constraints), do: type_schema(type, constraints)

  # --- the closed type table -------------------------------------------------------------------------------------

  defp type_schema({:array, inner}, constraints) do
    with {:ok, items} <- type_schema(inner, Keyword.get(constraints, :items, [])) do
      {:ok, %{"type" => "array", "items" => items, "maxItems" => @default_max_items}}
    end
  end

  defp type_schema(type, constraints) do
    type = Ash.Type.get_type(type)

    cond do
      Ash.Type.NewType.new_type?(type) ->
        type_schema(Ash.Type.NewType.subtype_of(type), Ash.Type.NewType.constraints(type, constraints))

      Spark.implements_behaviour?(type, Ash.Type.Enum) ->
        {:ok, %{"type" => "string", "enum" => Enum.map(type.values(), &to_string/1)}}

      true ->
        scalar(type, constraints)
    end
  end

  defp scalar(Ash.Type.String, c), do: {:ok, bounded_string(c)}
  defp scalar(Ash.Type.CiString, c), do: {:ok, bounded_string(c)}
  defp scalar(Ash.Type.UUID, _c), do: {:ok, %{"type" => "string", "format" => "uuid"}}
  defp scalar(Ash.Type.UUIDv7, _c), do: {:ok, %{"type" => "string", "format" => "uuid"}}
  defp scalar(Ash.Type.Integer, c), do: {:ok, bounded_integer(c)}
  defp scalar(Ash.Type.Float, _c), do: {:ok, %{"type" => "number"}}
  defp scalar(Ash.Type.Decimal, _c), do: {:ok, %{"type" => "string", "maxLength" => @default_max_length}}
  defp scalar(Ash.Type.Boolean, _c), do: {:ok, %{"type" => "boolean"}}
  defp scalar(Ash.Type.Date, _c), do: {:ok, %{"type" => "string", "format" => "date"}}
  defp scalar(Ash.Type.Time, _c), do: {:ok, %{"type" => "string", "format" => "time"}}

  defp scalar(type, _c) when type in [Ash.Type.DateTime, Ash.Type.UtcDatetime, Ash.Type.UtcDatetimeUsec, Ash.Type.NaiveDatetime],
    do: {:ok, %{"type" => "string", "format" => "date-time"}}

  defp scalar(Ash.Type.Atom, c) do
    case Keyword.get(c, :one_of) do
      [_ | _] = values -> {:ok, %{"type" => "string", "enum" => Enum.map(values, &to_string/1)}}
      _ -> :error
    end
  end

  defp scalar(_type, _c), do: :error

  defp bounded_string(c) do
    case Keyword.get(c, :max_length) do
      n when is_integer(n) and n > 0 -> %{"type" => "string", "maxLength" => n}
      _ -> %{"type" => "string", "maxLength" => @default_max_length}
    end
  end

  defp bounded_integer(c) do
    Enum.reduce([min: "minimum", max: "maximum"], %{"type" => "integer"}, fn {key, name}, acc ->
      case Keyword.get(c, key) do
        n when is_integer(n) -> Map.put(acc, name, n)
        _ -> acc
      end
    end)
  end

  # --- argument values -------------------------------------------------------------------------------------------

  defp value_ok?(%{"enum" => values}, value), do: is_binary(value) and value in values

  defp value_ok?(%{"type" => "string"} = schema, value) when is_binary(value) do
    case schema do
      %{"maxLength" => max} -> String.length(value) <= max
      %{"format" => "uuid"} -> match?({:ok, _}, Ecto.UUID.cast(value))
      _ -> true
    end
  end

  defp value_ok?(%{"type" => "integer"} = schema, value) when is_integer(value) do
    value >= Map.get(schema, "minimum", value) and value <= Map.get(schema, "maximum", value)
  end

  defp value_ok?(%{"type" => "number"}, value), do: is_number(value)
  defp value_ok?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp value_ok?(%{"type" => "array", "items" => items} = schema, value) when is_list(value) do
    length(value) <= Map.get(schema, "maxItems", length(value)) and Enum.all?(value, &value_ok?(items, &1))
  end
  defp value_ok?(_schema, _value), do: false

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil
end
