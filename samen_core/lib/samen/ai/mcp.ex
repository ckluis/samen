defmodule Samen.AI.Mcp do
  @moduledoc """
  The MCP server's protocol engine (ADR-043 §9): JSON-RPC over the tools generated from the host's JSON:API.

  A caller is an API key. What it may read over MCP is what it may read over `/api/v1`: one tool per read route
  (`Samen.AI.Mcp.Tools`), listed when `GET /api/help` lists that route for the same key, and run through Ash with the
  key's own actor (`Samen.AI.Mcp.Call`), so its scopes, its role, the resource's policies and the organization boundary
  all answer. The server is read-only. Every vault-routed field is `••••` on every plane, and a reveal grant never
  applies.

  `Samen.AI.Mcp.Endpoint` is the HTTP side: it authenticates the key, limits the rate and the body, and hands one
  decoded request here.

  ## Methods

  | method | answer |
  |---|---|
  | `initialize` | protocol `2025-03-26`, `tools` and `resources`, the pointer to `samen://help` |
  | `ping` | `{}` |
  | `tools/list` | the tools this key may call; an error, never a shorter list, when they cannot be listed |
  | `tools/call` | the result, or `isError: true` with `structuredContent.error` = `code`, `hint`, `help` |
  | `resources/list` | `samen://help` and `samen://help/<type>` for each type this key may use |
  | `resources/read` | the same description `GET /api/help` gives, with vault-routed fields described as masked |

  A request without an `id` is a notification and gets no answer. A batch, or anything that is not a request object, is
  `-32600`. An unknown method, a hidden or unknown resource and a hidden or unknown tool each get one fixed answer that
  repeats nothing the client sent.

  ## Surfaces

  The `:mcp` registry of `Samen.AI.ToolSurface` is `tool_names/0`: the generated names over the host's domains.
  `call_tool/4` asks the surface gate before it dispatches, so a tool that belongs to the agent loop is refused by name
  (ADR-047 §5.1a).

  ## Telemetry

    * `[:samen, :mcp, :tool_call, :start | :stop]`, with `tool` (a generated name, or `"unknown"`), `type`, `route_type`,
      `outcome` (`:ok` | `:error`), `error_code`, `org_id`, `key_id` and `count` (rows served).
    * `[:samen, :mcp, :tools_list]`, with the measurement `count`.

  No argument, value or client-supplied name is ever in an event.
  """

  alias Samen.AI.Chokepoint
  alias Samen.AI.Mcp.{Call, Scrub, Tools}
  alias Samen.AI.ToolSurface
  alias Samen.Api.Help
  alias Samen.Api.Help.ErrorHints
  alias Samen.Observability.Failure

  @protocol_version "2025-03-26"
  @server_name "samen-mcp"
  @server_version "2.0.0"
  @instructions "Read resource samen://help to learn what this key may do."
  @help_uri "samen://help"
  @default_help "/api/help"
  @json "application/json"

  @typedoc "`router:` (the host's `AshJsonApi.Router`) is required by every method that reads; `prefix:` and `help:` shape links."
  @type opts :: [router: module(), prefix: String.t(), help: String.t()]

  @doc "The MCP protocol version this server speaks."
  @spec protocol_version() :: String.t()
  def protocol_version, do: @protocol_version

  @doc "The server info `initialize` returns."
  @spec server_info() :: map()
  def server_info, do: %{"name" => @server_name, "version" => @server_version}

  @doc """
  The names of the generated tools over the host's domains that are in use (`Samen.Suites.on_domains/0`): the `:mcp` registry. `[]`
  when they cannot be listed, which `Samen.AI.Mcp.Tools` has then reported (the verifiers read the vocabulary itself and
  fail on that).
  """
  @spec tool_names() :: [String.t()]
  def tool_names do
    case Tools.vocabulary(Samen.Suites.on_domains()) do
      {:ok, tools} -> Enum.map(tools, & &1.name)
      {:error, :unavailable} -> []
    end
  end

  @doc "Answer one decoded JSON-RPC request for `actor` (the key's actor): `{:reply, response}` or `:noreply`."
  @spec handle_rpc(term(), term(), opts()) :: {:reply, map()} | :noreply
  def handle_rpc(actor, %{"method" => method} = request, opts) when is_binary(method) do
    case Map.fetch(request, "id") do
      :error -> :noreply
      {:ok, id} when is_binary(id) or is_integer(id) -> {:reply, answer(id, method(method, actor, params(request), opts))}
      _ -> {:reply, invalid_request()}
    end
  end

  def handle_rpc(_actor, _request, _opts), do: {:reply, invalid_request()}

  @doc "A JSON-RPC error object: a fixed `message`, and `data` when there is a hint to give."
  @spec error(term(), integer(), String.t(), map() | nil) :: map()
  def error(id, code, message, data \\ nil) do
    body = %{"code" => code, "message" => message}
    %{"jsonrpc" => "2.0", "id" => id, "error" => if(data, do: Map.put(body, "data", data), else: body)}
  end

  @doc "The answer to anything that is not one JSON-RPC request object (a batch included)."
  @spec invalid_request() :: map()
  def invalid_request, do: error(nil, -32_600, "invalid request")

  defp answer(id, {:ok, result}), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  defp answer(id, {:error, code, message}), do: error(id, code, message)
  defp answer(id, {:error, code, message, data}), do: error(id, code, message, data)

  defp params(request) do
    case Map.get(request, "params") do
      nil -> %{}
      %{} = params -> params
      _ -> :invalid
    end
  end

  # --- methods ---------------------------------------------------------------------------------------------------

  defp method(_method, _actor, :invalid, _opts), do: invalid_params()

  defp method("initialize", _actor, _params, _opts) do
    {:ok,
     %{
       "protocolVersion" => @protocol_version,
       "capabilities" => %{"tools" => %{"listChanged" => false}, "resources" => %{"subscribe" => false, "listChanged" => false}},
       "serverInfo" => server_info(),
       "instructions" => @instructions
     }}
  end

  defp method("ping", _actor, _params, _opts), do: {:ok, %{}}

  defp method("tools/list", actor, _params, opts) do
    case Tools.list(actor, router(opts)) do
      {:ok, tools} ->
        :telemetry.execute([:samen, :mcp, :tools_list], %{count: length(tools)}, %{})
        {:ok, %{"tools" => tools}}

      {:error, _reason} ->
        unavailable(opts)
    end
  rescue
    e -> failed(e, opts)
  end

  defp method("tools/call", actor, %{"name" => name} = params, opts) when is_binary(name) do
    case Map.get(params, "arguments") do
      nil -> {:ok, traced_call(actor, name, %{}, opts)}
      %{} = args -> {:ok, traced_call(actor, name, args, opts)}
      _ -> invalid_params()
    end
  end

  defp method("tools/call", _actor, _params, _opts), do: invalid_params()

  defp method("resources/list", actor, _params, opts) do
    types = actor |> Help.visible_types(router(opts)) |> Enum.sort()

    index = %{
      "uri" => @help_uri,
      "name" => "help",
      "description" => "What this key may do: every resource type it may read, with its actions.",
      "mimeType" => @json
    }

    details =
      for type <- types do
        %{
          "uri" => "#{@help_uri}/#{type}",
          "name" => "help: #{type}",
          "description" => "The fields, relations and actions of #{type} for this key.",
          "mimeType" => @json
        }
      end

    {:ok, %{"resources" => [index | details]}}
  rescue
    e -> failed(e, opts)
  end

  defp method("resources/read", actor, %{"uri" => uri}, opts) when is_binary(uri) do
    with {:ok, description} <- describe(uri, actor, opts),
         {:ok, _sealed} <- Chokepoint.seal(:mcp, [], meta: %{payload: Scrub.belt(description)}) do
      {:ok, %{"contents" => [%{"uri" => uri, "mimeType" => @json, "text" => Jason.encode!(description)}]}}
    else
      :not_found -> {:error, -32_002, "resource not found"}
      {:error, _refused} -> unavailable(opts)
    end
  rescue
    e -> failed(e, opts)
  end

  defp method("resources/read", _actor, _params, _opts), do: invalid_params()
  defp method(_unknown, _actor, _params, _opts), do: {:error, -32_601, "method not found"}

  defp describe(@help_uri, actor, opts), do: {:ok, Help.index(actor, router(opts), help_opts(opts))}
  defp describe(@help_uri <> "/" <> type, actor, opts), do: Help.resource(actor, router(opts), type, [delivery: :mcp] ++ help_opts(opts))
  defp describe(_other, _actor, _opts), do: :not_found

  defp invalid_params, do: {:error, -32_602, "invalid params"}

  defp failed(exception, opts) do
    Failure.report(:mcp_request, nil, exception)
    unavailable(opts)
  end

  # The list or the description could not be made: an error, never a shorter answer.
  defp unavailable(opts) do
    data = %{"code" => "service_unavailable", "hint" => ErrorHints.hint_text("service_unavailable", help(opts)), "help" => help(opts)}
    {:error, -32_603, "service unavailable", data}
  end

  # --- tools/call ------------------------------------------------------------------------------------------------

  @doc """
  Call the tool `name` as `actor`. The surface gate comes first: a tool registered for another surface answers
  `{:error, {:tool_off_surface, name, :mcp}}`. Any other name goes to `Samen.AI.Mcp.Call.run/5`, which gives an unknown
  name and a tool this caller may not use the same refusal.
  """
  @spec call_tool(term(), term(), term(), opts()) ::
          {:ok, map()} | {:error, Call.error()} | {:error, {:tool_off_surface, String.t(), :mcp}}
  def call_tool(actor, name, args, opts) do
    case ToolSurface.resolve(:mcp, name) do
      {:error, {:tool_off_surface, name, :mcp}} -> {:error, {:tool_off_surface, name, :mcp}}
      _on_surface_or_unknown -> Call.run(actor, router(opts), name, args, help: help(opts))
    end
  end

  defp traced_call(actor, name, args, opts) do
    meta = Map.merge(tool_meta(name, opts), caller_meta(actor))

    :telemetry.span([:samen, :mcp, :tool_call], meta, fn ->
      case call_tool(actor, name, args, opts) do
        {:ok, data} -> {tool_ok(data), Map.merge(meta, %{outcome: :ok, error_code: nil, count: rows(data)})}
        {:error, reason} -> tool_error(refusal(reason, actor, opts), meta)
      end
    end)
  end

  # On the wire a tool of another surface is one more name this key may not call.
  defp refusal({:tool_off_surface, _name, :mcp}, actor, opts), do: Call.refusal(actor, help: help(opts))
  defp refusal(%{} = error, _actor, _opts), do: error

  defp tool_ok(data) do
    %{"content" => [%{"type" => "text", "text" => Jason.encode!(data)}], "structuredContent" => data, "isError" => false}
  end

  defp tool_error(error, meta) do
    result = %{
      "content" => [%{"type" => "text", "text" => error["hint"] <> " tools/list names the tools this key may call."}],
      "structuredContent" => %{"error" => error},
      "isError" => true
    }

    {result, Map.merge(meta, %{outcome: :error, error_code: error["code"], count: 0})}
  end

  defp rows(%{"data" => rows}) when is_list(rows), do: length(rows)
  defp rows(_one), do: 1

  # Only a name of the vocabulary is recorded; any other is the client's own text.
  defp tool_meta(name, opts) do
    case Tools.lookup(router(opts), name) do
      {:ok, spec} -> %{tool: spec.name, type: spec.type, route_type: spec.route.type}
      _ -> %{tool: "unknown", type: nil, route_type: nil}
    end
  end

  defp caller_meta(%{} = actor) do
    key = Map.get(actor, :api_key)
    %{org_id: Map.get(actor, :org_id), key_id: if(is_map(key), do: Map.get(key, :id))}
  end

  defp caller_meta(_actor), do: %{org_id: nil, key_id: nil}

  defp router(opts), do: Keyword.fetch!(opts, :router)
  defp help(opts), do: Keyword.get(opts, :help, @default_help)
  defp help_opts(opts), do: Keyword.take(opts, [:prefix, :help])
end
