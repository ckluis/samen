defmodule Samen.AI.Mcp.Endpoint do
  @moduledoc """
  The MCP server over HTTP: the plug a host mounts next to its JSON:API, with the same router and key plug.

      samen_mcp_route(router: MyWeb.Api.Router, key_auth: MyWeb.Api.KeyAuthPlug)          # a Phoenix router
      forward("/mcp", to: Samen.AI.Mcp.Endpoint, router: …, key_auth: …)                  # a Plug.Router

  Each `POST` is one JSON-RPC request, answered on its own (no session). In order:

    1. A method other than `POST` is `405`.
    2. A request with an `Origin` header is `403` unless the origin is listed, exactly, in
       `config :samen_core, Samen.AI.Mcp, allowed_origins: ["https://client.example"]` (default `[]`). An MCP client that is
       not a web page sends none.
    3. The host's key plug runs, as it does for the API. A key that could not be checked is the plug's own `503`; an actor
       that does not carry its key, or none, is `401` with `WWW-Authenticate: Bearer`.
    4. `Samen.AI.Mcp.RateLimit`: over the key's limit is `429` with `Retry-After`.
    5. The body must be `application/json` (`415`) of at most 64 KB (`413`) and valid JSON (`400`).
    6. `Samen.AI.Mcp.handle_rpc/3` answers: `200` with the response, as one server-sent event when the client accepts
       `text/event-stream`, else as JSON; `202` with no body for a notification.

  Every answer is `Cache-Control: private, no-store`, `Vary: Authorization, Accept, Origin` and `nosniff`, and no error
  repeats anything the client sent.

  Options: `:router` and `:key_auth` are required; `:prefix` (default `"/api/v1"`) and `:help` (default `"/api/help"`) are
  where the host mounts the API and its help, and only shape links.
  """
  @behaviour Plug

  import Plug.Conn

  alias Samen.AI.Mcp
  alias Samen.AI.Mcp.RateLimit
  alias Samen.Api.Help.ErrorHints

  @max_body 64 * 1024
  @retry_after 5

  @impl true
  def init(opts) do
    %{
      router: Keyword.fetch!(opts, :router),
      key_auth: Keyword.fetch!(opts, :key_auth),
      prefix: Keyword.get(opts, :prefix, "/api/v1"),
      help: Keyword.get(opts, :help, "/api/help")
    }
  end

  @impl true
  def call(conn, opts) do
    conn = private_headers(conn)

    with :ok <- post(conn),
         :ok <- origin(conn),
         {:ok, conn, actor} <- authenticate(conn, opts.key_auth),
         :ok <- rate(conn, actor),
         {:ok, request, conn} <- request(conn) do
      rpc_opts = [router: opts.router, prefix: opts.prefix, help: opts.help]

      case Mcp.handle_rpc(actor, request, rpc_opts) do
        {:reply, response} -> respond(conn, response)
        :noreply -> conn |> send_resp(202, "") |> halt()
      end
    else
      {:halted, conn} -> conn
      refusal -> refuse(conn, refusal, opts.help)
    end
  end

  defp post(%{method: "POST"}), do: :ok
  defp post(_conn), do: :method_not_allowed

  defp origin(conn) do
    allowed = Application.get_env(:samen_core, Mcp, []) |> Keyword.get(:allowed_origins, [])
    if Enum.all?(get_req_header(conn, "origin"), &(&1 in allowed)), do: :ok, else: :foreign_origin
  end

  # The host's own key plug, run as the API runs it. Its refusal (a halted conn) is the answer; an actor that does not
  # carry the key map is not a key request.
  defp authenticate(conn, key_auth) do
    conn = key_auth.call(conn, key_auth.init([]))

    if conn.halted do
      {:halted, conn}
    else
      case Ash.PlugHelpers.get_actor(conn) do
        %{api_key: %{}} = actor -> {:ok, conn, actor}
        _ -> :unauthorized
      end
    end
  end

  defp rate(conn, actor), do: actor |> bucket(conn) |> RateLimit.hit()

  # One bucket per key: its id, or, for a key plug that does not put the id on the key map, the digest of the credential
  # that was just checked.
  defp bucket(%{api_key: %{id: id}}, _conn) when is_binary(id), do: id
  defp bucket(_actor, conn), do: :crypto.hash(:sha256, get_req_header(conn, "authorization"))

  # --- the request -----------------------------------------------------------------------------------------------

  # The host's endpoint may have parsed the body already (`Plug.Parsers`); otherwise it is read here.
  defp request(conn) do
    cond do
      not json?(conn) -> :unsupported_media_type
      declared_length(conn) > @max_body -> :too_large
      true -> body(conn, conn.body_params)
    end
  end

  defp body(conn, %Plug.Conn.Unfetched{}) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} when byte_size(body) <= @max_body -> decode(body, conn)
      {:ok, _body, _conn} -> :too_large
      {:more, _partial, _conn} -> :too_large
      {:error, _reason} -> :unreadable
    end
  end

  # `Plug.Parsers` puts a JSON value that is not an object (a batch) under `_json`: not one request object.
  defp body(conn, parsed) do
    if byte_size(Jason.encode!(parsed)) > @max_body, do: :too_large, else: {:ok, parsed, conn}
  end

  defp decode(body, conn) do
    case Jason.decode(body) do
      {:ok, request} -> {:ok, request, conn}
      {:error, _} -> :unreadable
    end
  end

  defp json?(conn) do
    case get_req_header(conn, "content-type") do
      [type | _] -> type |> String.downcase() |> String.split(";") |> hd() |> String.trim() == "application/json"
      [] -> false
    end
  end

  defp declared_length(conn) do
    with [value | _] <- get_req_header(conn, "content-length"), {length, ""} <- Integer.parse(value), do: length, else: (_ -> 0)
  end

  # --- the response ----------------------------------------------------------------------------------------------

  defp respond(conn, response) do
    json = Jason.encode!(response)

    if conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/event-stream")) do
      conn |> put_resp_content_type("text/event-stream") |> send_resp(200, "event: message\ndata: " <> json <> "\n\n") |> halt()
    else
      send_json(conn, 200, response)
    end
  end

  defp refuse(conn, refusal, help) do
    case refusal do
      :method_not_allowed ->
        conn |> put_resp_header("allow", "POST") |> send_resp(405, "") |> halt()

      :foreign_origin ->
        send_json(conn, 403, Mcp.error(nil, -32_000, "origin not allowed"))

      :unauthorized ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> send_json(401, Mcp.error(nil, -32_001, "unauthorized"))

      {:error, {:rate_limited, seconds}} ->
        conn |> put_resp_header("retry-after", Integer.to_string(seconds)) |> send_json(429, coded("rate_limited", "rate limited", help))

      {:error, :unavailable} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(@retry_after))
        |> send_json(503, coded("service_unavailable", "service unavailable", help))

      :unsupported_media_type ->
        send_json(conn, 415, Mcp.error(nil, -32_600, "the body must be application/json"))

      :too_large ->
        send_json(conn, 413, Mcp.error(nil, -32_600, "the body is larger than 64 KB"))

      :unreadable ->
        send_json(conn, 400, Mcp.error(nil, -32_700, "parse error"))
    end
  end

  defp coded(code, message, help),
    do: Mcp.error(nil, -32_000, message, %{"code" => code, "hint" => ErrorHints.hint_text(code, help), "help" => help})

  defp send_json(conn, status, body), do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body)) |> halt()

  defp private_headers(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("vary", "Authorization, Accept, Origin")
    |> put_resp_header("x-content-type-options", "nosniff")
  end
end
