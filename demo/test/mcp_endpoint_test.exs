defmodule Demo.McpEndpointTest do
  @moduledoc """
  The MCP server over HTTP (`Samen.AI.Mcp.Endpoint`), through the demo's own router: who is served, what a refusal looks
  like, the rate and body limits, the protocol methods, and what telemetry carries.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase

  import ExUnit.CaptureLog

  alias Samen.AI.Mcp.RateLimit

  @read %{"all" => ["read"]}

  setup do
    RateLimit.reset()
    before = Application.get_env(:samen_core, Samen.AI.Mcp)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, Samen.AI.Mcp, before), else: Application.delete_env(:samen_core, Samen.AI.Mcp)
    end)

    %{org: mk_org("McpEndpoint")}
  end

  defp key(org, scopes \\ @read, opts \\ []), do: org.id |> mk_api_key([scopes: scopes] ++ opts) |> elem(0)

  defp post(body, raw, headers \\ []) do
    base = [{"content-type", "application/json"}, {"accept", "application/json"}]
    auth = if raw, do: [{"authorization", "Bearer " <> raw}], else: []

    conn(:post, "/mcp", if(is_binary(body), do: body, else: Jason.encode!(body)))
    |> then(&Enum.reduce(base ++ auth ++ headers, &1, fn {k, v}, c -> put_req_header(c, k, v) end))
    |> DemoWeb.Router.call(DemoWeb.Router.init([]))
  end

  defp rpc(method, params \\ %{}), do: %{"jsonrpc" => "2.0", "id" => 7, "method" => method, "params" => params}

  defp ok!(method, params, raw) do
    conn = post(rpc(method, params), raw)
    assert conn.status == 200
    assert %{"jsonrpc" => "2.0", "id" => 7} = body = Jason.decode!(conn.resp_body)
    body
  end

  defp call(tool, args, raw), do: ok!("tools/call", %{"name" => tool, "arguments" => args}, raw)["result"]

  describe "who is served" do
    test "RED: no-key POST /mcp is 401 with WWW-Authenticate, and so is a forged one; CONTROL: a good key initializes", %{org: org} do
      for raw <- [nil, "forged-key"] do
        conn = post(rpc("initialize"), raw)
        assert conn.status == 401
        assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
        refute conn.resp_body =~ "forged-key"
      end

      result = ok!("initialize", %{}, key(org))["result"]
      assert result["protocolVersion"] == "2025-03-26"
      assert result["serverInfo"]["name"] == "samen-mcp"
      assert result["instructions"] =~ "samen://help"
      assert result["capabilities"] == %{"tools" => %{"listChanged" => false}, "resources" => %{"subscribe" => false, "listChanged" => false}}
    end

    test "RED: an actor that carries no key is 401; CONTROL: the same plug with the key map serves" do
      opts = fn plug -> Samen.AI.Mcp.Endpoint.init(router: DemoWeb.Api.Router, key_auth: plug) end

      request = fn plug ->
        conn(:post, "/", Jason.encode!(rpc("ping")))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer x")
        |> Samen.AI.Mcp.Endpoint.call(opts.(plug))
      end

      assert request.(Demo.McpEndpointTest.KeylessActor).status == 401
      assert request.(Demo.McpEndpointTest.KeyedActor).status == 200
    end

    test "RED: a key lookup that FAILED is 503 + Retry-After over /mcp, never 401; CONTROL: healthy is 200", %{org: org} do
      raw = key(org)
      assert post(rpc("ping"), raw).status == 200

      table = AshPostgres.DataLayer.Info.table(Samen.Scopes.Identity.ApiKey)

      log =
        capture_log(fn ->
          Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE #{table} RENAME TO #{table}_broken", [])
          send(self(), {:conn, post(rpc("ping"), raw)})
        end)

      assert_received {:conn, conn}
      assert conn.status == 503
      assert [retry] = get_resp_header(conn, "retry-after")
      assert String.to_integer(retry) > 0
      assert get_resp_header(conn, "www-authenticate") == []
      refute conn.resp_body =~ "result"
      refute conn.resp_body <> log =~ raw
    end

    test "RED: a request with a foreign Origin is 403 before the key is looked at; CONTROL: a listed origin and no origin are served", %{org: org} do
      raw = key(org)
      conn = post(rpc("ping"), raw, [{"origin", "https://other.example"}])
      assert conn.status == 403
      refute conn.resp_body =~ "other.example"
      assert post(rpc("ping"), nil, [{"origin", "https://other.example"}]).status == 403

      assert post(rpc("ping"), raw).status == 200
      Application.put_env(:samen_core, Samen.AI.Mcp, allowed_origins: ["https://client.example"])
      assert post(rpc("ping"), raw, [{"origin", "https://client.example"}]).status == 200
      assert post(rpc("ping"), raw, [{"origin", "https://client.example.other.example"}]).status == 403
    end

    test "RED: GET is 405 with Allow: POST; CONTROL: POST answers", %{org: org} do
      raw = key(org)

      conn =
        conn(:get, "/mcp")
        |> put_req_header("authorization", "Bearer " <> raw)
        |> DemoWeb.Router.call(DemoWeb.Router.init([]))

      assert conn.status == 405
      assert get_resp_header(conn, "allow") == ["POST"]
      assert post(rpc("ping"), raw).status == 200
    end

    test "RED: MCP responses are private, no-store and nosniff, refusals included; CONTROL: they are the answers a client gets", %{org: org} do
      raw = key(org)

      for {conn, status} <- [
            {post(rpc("tools/list"), raw), 200},
            {post(rpc("ping"), nil), 401},
            {post(rpc("ping"), raw, [{"origin", "https://other.example"}]), 403},
            {post("not json", raw), 400}
          ] do
        assert conn.status == status
        assert get_resp_header(conn, "cache-control") == ["private, no-store"]
        assert [vary] = get_resp_header(conn, "vary")
        assert vary =~ "Authorization"
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      end
    end
  end

  describe "limits" do
    test "RED: the 61st call in a minute is 429 with Retry-After, counted and not logged; CONTROL: the 60th is served and another key is not affected", %{org: org} do
      raw = key(org)
      other = key(org)
      attach([:samen, :mcp, :rate_limited])
      # the 61 calls must fall in one clock minute
      if rem(System.system_time(:second), 60) > 50, do: Process.sleep((61 - rem(System.system_time(:second), 60)) * 1000)
      RateLimit.reset()

      for _ <- 1..60, do: assert(post(rpc("ping"), raw).status == 200)

      log = capture_log(fn -> send(self(), {:conn, post(rpc("ping"), raw)}) end)
      assert_received {:conn, conn}
      assert conn.status == 429
      assert [retry] = get_resp_header(conn, "retry-after")
      assert String.to_integer(retry) in 1..60
      assert %{"error" => %{"data" => %{"code" => "rate_limited", "hint" => hint, "help" => "/api/help"}}} = Jason.decode!(conn.resp_body)
      assert hint =~ "Retry-After"
      assert log == ""
      assert_received {:telemetry, [:samen, :mcp, :rate_limited], %{count: 1}, meta}
      assert meta == %{}

      assert post(rpc("ping"), other).status == 200
    end

    test "RED: a body over 64 KB is 413, whether its length is declared or not; CONTROL: one just under is read", %{org: org} do
      raw = key(org)
      body = fn size -> rpc("ping", %{"pad" => ""}) |> Jason.encode!() |> then(&String.replace(&1, ~s("pad":""), ~s("pad":"#{String.duplicate("a", size - byte_size(&1))}"))) end

      assert byte_size(body.(64 * 1024)) == 64 * 1024
      assert post(body.(64 * 1024), raw).status == 200
      assert post(body.(64 * 1024 + 1), raw).status == 413
      assert post(body.(1024), raw, [{"content-length", "65537"}]).status == 413

      # a host endpoint that parsed the body already is held to the same size
      parsed = fn size ->
        conn(:post, "/mcp", "")
        |> Map.put(:body_params, Jason.decode!(body.(size)))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> raw)
        |> DemoWeb.Router.call(DemoWeb.Router.init([]))
      end

      assert parsed.(1024).status == 200
      assert parsed.(70_000).status == 413
    end

    test "RED: a body that is not application/json is 415 and one that is not JSON is 400; CONTROL: a charset parameter is fine", %{org: org} do
      raw = key(org)
      assert post(rpc("ping"), raw, [{"content-type", "text/plain"}]).status == 415

      conn = post("{secret-looking", raw)
      assert conn.status == 400
      assert Jason.decode!(conn.resp_body)["error"] == %{"code" => -32_700, "message" => "parse error"}

      assert post(rpc("ping"), raw, [{"content-type", "application/json; charset=utf-8"}]).status == 200
    end
  end

  describe "the protocol" do
    test "RED: a batch, a non-object and a malformed id are -32600, an unknown method is -32601 and nothing sent is repeated; CONTROL: ping", %{org: org} do
      raw = key(org)
      error = fn body -> post(body, raw) |> Map.fetch!(:resp_body) |> Jason.decode!() |> Map.fetch!("error") end

      for body <- [[rpc("ping")], [], "text", 3, %{"id" => 1}, %{"id" => 1, "method" => 5}, %{"id" => %{"a" => 1}, "method" => "ping"}] do
        assert error.(Jason.encode!(body)) == %{"code" => -32_600, "message" => "invalid request"}
      end

      assert error.(rpc("zz/leaky-method")) == %{"code" => -32_601, "message" => "method not found"}
      assert error.(rpc("tools/call", %{"name" => 5})) == %{"code" => -32_602, "message" => "invalid params"}
      assert error.(rpc("tools/call", %{"name" => "contact_index", "arguments" => [1]})) == %{"code" => -32_602, "message" => "invalid params"}
      assert error.(rpc("ping", [1])) == %{"code" => -32_602, "message" => "invalid params"}
      assert ok!("ping", %{}, raw)["result"] == %{}
    end

    test "a notification is 202 with no body, and a batch parsed by the host's endpoint is refused too", %{org: org} do
      raw = key(org)
      conn = post(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}, raw)
      assert {conn.status, conn.resp_body} == {202, ""}

      batch =
        conn(:post, "/mcp", "")
        |> Map.put(:body_params, %{"_json" => [rpc("ping")]})
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> raw)
        |> DemoWeb.Router.call(DemoWeb.Router.init([]))

      assert Jason.decode!(batch.resp_body)["error"]["code"] == -32_600
    end

    test "Accept: text/event-stream frames the answer as one message event; without it the answer is JSON", %{org: org} do
      raw = key(org)
      conn = post(rpc("ping"), raw, [{"accept", "application/json, text/event-stream"}])
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
      assert "event: message\ndata: " <> rest = conn.resp_body
      assert String.ends_with?(rest, "\n\n")
      assert Jason.decode!(String.trim(rest))["id"] == 7

      assert ["application/json" <> _] = get_resp_header(post(rpc("ping"), raw), "content-type")
    end
  end

  describe "tools" do
    test "RED: a key scoped identity:read is not listed contact_index over /mcp and calling it is refused; CONTROL: crm:read lists and reads it", %{org: org} do
      contact = mk_contact(org.id, %{display_name: "Listed"})
      crm = key(org, %{"crm" => ["read"]})
      identity = key(org, %{"identity" => ["read"]})
      names = fn raw -> ok!("tools/list", %{}, raw)["result"]["tools"] |> Enum.map(& &1["name"]) end

      assert "contact_index" in names.(crm)
      result = call("contact_index", %{}, crm)
      assert result["isError"] == false
      assert [%{"id" => id}] = result["structuredContent"]["data"]
      assert id == contact.id
      assert [%{"type" => "text", "text" => text}] = result["content"]
      assert Jason.decode!(text) == result["structuredContent"]

      refute "contact_index" in names.(identity)
      refused = call("contact_index", %{}, identity)
      assert refused["isError"] == true
      assert %{"code" => "forbidden", "hint" => _, "help" => "/api/help"} = refused["structuredContent"]["error"]
      refute Jason.encode!(refused) =~ contact.id
    end

    test "RED: an old tool name, an unknown one, a hidden one and an agent's tool are refused with one answer that points at tools/list; CONTROL: a listed tool answers", %{org: org} do
      raw = key(org, %{"identity" => ["read"]})
      answers = for name <- ["browse", "search", "drafts", "action_proposals", "nope", "contact_index", "fetch_record"], do: call(name, %{}, raw)

      assert [one] = Enum.uniq(answers)
      assert one["isError"] == true
      assert [%{"text" => text}] = one["content"]
      assert text =~ "tools/list"
      assert call("user_index", %{}, raw)["isError"] == false
    end

    test "RED: a tool list that cannot be made is an error with a hint, not a shorter list; CONTROL: the host's router lists", %{org: org} do
      actor = api_get("/orgs", key(org)).private.samen_api_actor
      request = rpc("tools/list")

      assert {:reply, %{"result" => %{"tools" => [_ | _]}}} = Samen.AI.Mcp.handle_rpc(actor, request, router: DemoWeb.Api.Router)

      capture_log(fn ->
        assert {:reply, %{"error" => error} = reply} = Samen.AI.Mcp.handle_rpc(actor, request, router: Demo.McpEndpointTest.BrokenRouter)
        refute Map.has_key?(reply, "result")
        assert error["code"] == -32_603
        assert %{"code" => "service_unavailable", "hint" => _, "help" => "/api/help"} = error["data"]
      end)
    end
  end

  describe "samen://help" do
    test "the index and a type are what /api/help gives the same key, with every vault-routed field described as masked", %{org: org} do
      raw = key(org, %{"crm" => ["read"]})
      read = fn uri -> ok!("resources/read", %{"uri" => uri}, raw)["result"]["contents"] end

      assert [%{"uri" => "samen://help", "mimeType" => "application/json", "text" => text}] = read.("samen://help")
      assert Jason.decode!(text) == Jason.decode!(help(raw, "/api/help").resp_body)

      assert [%{"text" => detail}] = read.("samen://help/contact")
      http = Jason.decode!(help(raw, "/api/help/contact").resp_body)
      mcp = Jason.decode!(detail)
      assert Map.delete(mcp, "fields") == Map.delete(http, "fields")
      pii = Enum.filter(mcp["fields"], & &1["pii"])
      assert pii != [] and Enum.all?(pii, &(&1["delivery"] == "masked"))
      assert Enum.any?(http["fields"], &(&1["pii"] and &1["delivery"] == "clear"))
    end

    test "resources/list names the types this key may use and no other", %{org: org} do
      uris = fn raw -> ok!("resources/list", %{}, raw)["result"]["resources"] |> Enum.map(& &1["uri"]) end
      assert uris.(key(org, %{"crm" => ["read"]})) == ["samen://help", "samen://help/contact"]
      assert "samen://help/user" in uris.(key(org, %{"identity" => ["read"]}))
    end

    test "RED: a hidden type, an unknown one and a foreign address get the identical error; CONTROL: a visible type is read", %{org: org} do
      raw = key(org, %{"crm" => ["read"]})
      errors = for uri <- ["samen://help/user", "samen://help/nope", "file:///etc/hosts", "samen://other"], do: ok!("resources/read", %{"uri" => uri}, raw)

      assert [%{"error" => %{"code" => -32_002, "message" => "resource not found"}}] = Enum.uniq(errors)
      assert ok!("resources/read", %{"uri" => "samen://help/contact"}, raw)["result"]
    end
  end

  describe "telemetry" do
    test "RED: a call's event carries only the listed keys, no argument, value or unknown name; CONTROL: the tool, the outcome and the count are there", %{org: org} do
      mk_contact(org.id, %{display_name: "Zxtelemetrycanary"})
      {raw, row} = mk_api_key(org.id, scopes: @read)
      attach([:samen, :mcp, :tool_call, :stop])
      attach([:samen, :mcp, :tools_list])

      call("contact_index", %{"limit" => 5}, raw)
      assert_received {:telemetry, [:samen, :mcp, :tool_call, :stop], %{duration: _}, meta}

      assert Map.delete(meta, :telemetry_span_context) == %{
               tool: "contact_index",
               type: "contact",
               route_type: :index,
               outcome: :ok,
               error_code: nil,
               org_id: org.id,
               key_id: row.id,
               count: 1
             }

      call("zz-client-text", %{"q" => "Zxargument"}, raw)
      assert_received {:telemetry, [:samen, :mcp, :tool_call, :stop], _, refused}
      assert %{tool: "unknown", type: nil, outcome: :error, error_code: "forbidden", count: 0} = refused
      refute inspect(refused) =~ "zz-client-text"
      refute inspect(refused) =~ "Zxargument"

      listed = ok!("tools/list", %{}, raw)["result"]["tools"]
      count = length(listed)
      assert_received {:telemetry, [:samen, :mcp, :tools_list], %{count: ^count}, %{}}
    end
  end

  defp help(raw, path) do
    conn(:get, path) |> put_req_header("authorization", "Bearer " <> raw) |> DemoWeb.Router.call(DemoWeb.Router.init([]))
  end

  defp attach(event) do
    id = {__MODULE__, event, make_ref()}
    :telemetry.attach(id, event, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward(event, measurements, meta, pid), do: send(pid, {:telemetry, event, measurements, meta})
end

defmodule Demo.McpEndpointTest.BrokenRouter do
  @moduledoc "A router one of whose domains cannot be listed."
  def domains, do: [Demo.Crm, Enum]
end

defmodule Demo.McpEndpointTest.KeylessActor do
  @moduledoc "A key plug whose actor does not carry its key."
  def init(opts), do: opts
  def call(conn, _opts), do: Ash.PlugHelpers.set_actor(conn, %{id: "u", org_id: Ecto.UUID.generate(), role: :owner, plane: :tenant})
end

defmodule Demo.McpEndpointTest.KeyedActor do
  @moduledoc "The control: the same actor with a key map."
  def init(opts), do: opts

  def call(conn, _opts) do
    org_id = Ecto.UUID.generate()
    key = %{org_id: org_id, plane: :tenant, scopes: %{"all" => ["read"]}, minter_role: :owner}
    Ash.PlugHelpers.set_actor(conn, %{id: "u", org_id: org_id, role: :owner, plane: :tenant, api_key: key})
  end
end
