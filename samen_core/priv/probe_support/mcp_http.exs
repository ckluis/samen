defmodule Samen.Probe.McpHttp do
  @moduledoc """
  The MCP checks of the generated-app probes, over real HTTP. The boot scripts of `gen_app_web_probe.exs` and
  `gen_app_flagship_probe.exs` load this file and call `run!/3` against the running generated app:

    1. `POST /mcp` without a key answers 401 and names no tool;
    2. `initialize` with a tenant key answers protocol version 2025-03-26;
    3. `tools/list` names exactly the read routes `GET /api/help/record` gives the same key;
    4. `record_index` returns the seeded row, without the values and field names that are off its allowlist.

  Every line starts with the caller's `tag`; a failed check prints `<tag> FAIL: ...` and halts with 1.
  """

  @doc "Runs the checks. Options: `:tag`, `:row` (the seeded row's name), `:hidden` (values that must not appear)."
  def run!(base_url, raw_key, opts) do
    tag = Keyword.fetch!(opts, :tag)
    row = Keyword.fetch!(opts, :row)
    hidden = Keyword.fetch!(opts, :hidden)
    auth = [{~c"authorization", String.to_charlist("Bearer " <> raw_key)}]

    {code, body} = rpc(base_url, [], "tools/list", %{})
    check!(tag, code == 401 and not (body =~ "record_"), "POST /mcp (key-less) → 401", {code, body})

    {code, body} =
      rpc(base_url, auth, "initialize", %{
        "protocolVersion" => "2025-03-26",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "probe", "version" => "1"}
      })

    version = code == 200 && Jason.decode!(body)["result"]["protocolVersion"]
    check!(tag, version == "2025-03-26", "POST /mcp initialize (tenant key) → 2025-03-26", {code, body})

    {help_code, help_body} = request(:get, {~c"#{base_url}/api/help/record", auth ++ [{~c"accept", ~c"application/json"}]})
    check!(tag, help_code == 200, "GET /api/help/record (tenant key) → 200", {help_code, help_body})

    routes =
      for %{"class" => "read", "method" => "GET", "route" => route} <- Jason.decode!(help_body)["actions"], do: "record_" <> route

    {code, body} = rpc(base_url, auth, "tools/list", %{})
    tools = if code == 200, do: Enum.map(Jason.decode!(body)["result"]["tools"], & &1["name"]), else: []

    # Two routes at least (get and index), so an empty list on both sides never passes.
    check!(
      tag,
      length(routes) >= 2 and Enum.sort(tools) == Enum.sort(routes),
      "POST /mcp tools/list == the read routes of /api/help/record (#{Enum.join(Enum.sort(routes), ", ")})",
      {code, body}
    )

    {code, body} = rpc(base_url, auth, "tools/call", %{"name" => "record_index", "arguments" => %{}})
    data = (code == 200 && Jason.decode!(body)["result"]["structuredContent"]["data"]) || []

    check!(tag, Enum.any?(data, &(&1["name"] == row)), "POST /mcp record_index (tenant key) → the seeded row", {code, body})

    check!(
      tag,
      not Enum.any?(data, &(Map.has_key?(&1, "secret") or Map.has_key?(&1, "org_id"))) and
        not String.contains?(body, hidden),
      "POST /mcp record_index omits the un-allowlisted secret/org_id",
      {code, body}
    )

    :ok
  end

  defp rpc(base_url, headers, method, params) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    request(:post, {~c"#{base_url}/mcp", headers, ~c"application/json", body})
  end

  defp request(method, request) do
    case :httpc.request(method, request, [], body_format: :binary) do
      {:ok, {{_, code, _}, _headers, body}} -> {code, body}
      other -> raise "HTTP #{method} failed: #{inspect(other)}"
    end
  end

  defp check!(tag, true, message, _answer), do: IO.puts("#{tag}: #{message}")

  defp check!(tag, _failed, message, {code, body}) do
    IO.puts("#{tag} FAIL: expected #{message}; got #{code}")
    IO.puts(String.slice(body, 0, 2000))
    System.halt(1)
  end
end
