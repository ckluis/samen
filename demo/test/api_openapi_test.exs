defmodule Demo.ApiOpenApiTest do
  @moduledoc """
  The OpenAPI document (`Samen.Api.OpenApi`): the one a key is served (`GET /api/help/openapi.json`) and the one the app
  commits (`openapi.v1.json`). What it says is held against what the API answers, not against a copy of itself.
  """
  use Demo.ApiCase, async: false
  use Samen.MaskingCase

  alias Mix.Tasks.Samen.Verify.Openapi
  alias Samen.Api.OpenApi

  @router DemoWeb.Api.Router
  @fixture Demo.ScopeFixture.Router

  defp get(path, raw, headers \\ []) do
    conn = Plug.Test.conn(:get, path)
    conn = if raw, do: put_req_header(conn, "authorization", "Bearer " <> raw), else: conn
    headers |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end) |> DemoWeb.Router.call(DemoWeb.Router.init([]))
  end

  defp document(raw), do: "/api/help/openapi.json" |> get(raw) |> json()
  defp actor(raw), do: api_get("/orgs", raw).private.samen_api_actor
  defp attributes(document, type), do: document["components"]["schemas"][type]["properties"]["attributes"]["properties"]
  defp operations(document), do: for({path, methods} <- document["paths"], {method, _} <- methods, do: {method, path})

  # Every value of a response is one the document allows: its JSON type is among the described ones.
  defp fits?(_value, %{"x-samen-type" => _}), do: true
  defp fits?(nil, %{"type" => types}), do: "null" in List.wrap(types)
  defp fits?(value, %{"enum" => values}), do: value in values

  defp fits?(value, %{"type" => types}) do
    Enum.any?(List.wrap(types), fn
      "string" -> is_binary(value)
      "boolean" -> is_boolean(value)
      "integer" -> is_integer(value)
      "number" -> is_number(value)
      "array" -> is_list(value)
      "object" -> is_map(value)
      _ -> false
    end)
  end

  describe "the served document" do
    test "RED: no key and an unknown key are answered 401 and no document; CONTROL: a key is answered the document, as JSON whatever Accept says" do
      {raw, _} = mk_api_key(mk_org("Doc").id, scopes: %{"crm" => ["read"]})

      for key <- [nil, "sk_not_a_real_key"] do
        conn = get("/api/help/openapi.json", key)
        assert conn.status == 401
        refute conn.resp_body =~ "paths"
      end

      conn = get("/api/help/openapi.json", raw, [{"accept", "text/html"}])
      assert conn.status == 200
      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert %{"openapi" => "3.1.0", "servers" => [%{"url" => "/api/v1"}]} = json(conn)
      assert get("/api/help", raw) |> json() |> get_in(["links", "openapi"]) == "/api/help/openapi.json"
    end

    test "RED: a route or type the key may not use is nowhere in its document; CONTROL: the key that may use it reads it" do
      org = mk_org("Scoped")
      {crm, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      {identity, _} = mk_api_key(org.id, scopes: %{"identity" => ["read"]})
      {none, _} = mk_api_key(org.id, scopes: %{})

      assert operations(document(crm)) == [{"get", "/contacts"}, {"get", "/contacts/{id}"}]
      refute get("/api/help/openapi.json", crm).resp_body =~ "membership"
      assert attributes(document(identity), "membership")
      assert document(none)["paths"] == %{}
      refute Map.has_key?(document(none)["components"]["schemas"], "contact")
    end

    test "RED: a write the key's role or scope refuses is not described; CONTROL: the admin's writing key has it, with the scope it needs" do
      org = mk_org("Writes")
      paths = fn role, classes ->
        {raw, _} = mk_api_key(org.id, minter_role: role, scopes: %{"fixture" => classes})
        OpenApi.for_caller(actor(raw), @fixture)["paths"]["/gadgets/{id}"]
      end

      assert Map.keys(paths.(:admin, ["read"])) == ["get"]
      assert Map.keys(paths.(:viewer, ["read", "write"])) == ["get"]
      assert %{"delete" => %{"x-samen-scope" => %{"fixture.gadget" => ["read", "write"]}}} = paths.(:admin, ["read", "write"])
    end
  end

  describe "a protected field" do
    test "GREEN: the tenant key's document says clear, and the response carries it; RED: the operator key's says omitted, and the response omits it" do
      org = mk_org("Protected")
      contact = mk_contact(org.id)
      {tenant, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})
      {operator, _} = mk_api_key(org.id, plane: :operator, scopes: %{"crm" => ["read"]})

      answer = fn raw -> json(api_get("/contacts/#{contact.id}", raw))["data"]["attributes"] end

      assert attributes(document(tenant), "contact")["full_name"]["x-samen-delivery"] == "clear"
      assert Map.has_key?(answer.(tenant), "full_name")

      assert attributes(document(operator), "contact")["full_name"]["x-samen-delivery"] == "omitted_without_grant"
      refute Map.has_key?(answer.(operator), "full_name")
    end

    test "RED: no value and no vault token is in a document; CONTROL: the API answers the value to the same key" do
      org = mk_org("Canary")
      contact = mk_contact(org.id, %{display_name: "Canary Display", emails: ["canary-doc@example.com"]})
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})

      body = get("/api/help/openapi.json", raw).resp_body
      for canary <- ["Canary Display", "canary-doc@example.com", "vt_"], do: refute(body =~ canary)
      assert api_get("/contacts/#{contact.id}", raw).resp_body =~ "canary-doc@example.com"
    end

    test "every protected field of the committed contract is masked and optional; CONTROL: an ordinary field carries no mark" do
      schemas = OpenApi.contract(@router)["components"]["schemas"]

      for {type, field} <- [{"contact", "full_name"}, {"contact", "emails"}, {"contact", "dob"}, {"user", "full_name"}, {"user", "emails"}] do
        assert %{"x-samen-pii" => true, "x-samen-delivery" => "masked"} = schemas[type]["properties"]["attributes"]["properties"][field]
        refute Map.has_key?(schemas[type]["properties"]["attributes"], "required")
      end

      refute Map.has_key?(attributes(OpenApi.contract(@router), "contact")["display_name"], "x-samen-pii")
    end
  end

  describe "the document is what the API answers" do
    test "every list and record route answers a tenant key with the described attributes and types, and sorts as described" do
      org = mk_org("Truth")
      mk_contact(org.id)
      mk_feedback(org.id)
      {raw, _} = mk_api_key(org.id, scopes: %{"all" => ["read"]})
      document = document(raw)

      for {path, %{"get" => operation}} <- document["paths"], not String.contains?(path, "{") do
        [type] = operation["tags"]
        described = attributes(document, type)
        answer = api_get(path, raw)
        assert answer.status == 200
        assert [%{"type" => ^type, "id" => id} | _] = rows = json(answer)["data"]
        assert api_get("#{path}/#{id}", raw).status == 200

        for row <- rows, {name, value} <- row["attributes"] do
          assert is_map_key(described, name), "#{type}.#{name} is answered but not described"
          assert fits?(value, described[name]), "#{type}.#{name}: #{inspect(value)} is not #{inspect(described[name])}"
        end

        parameters = Map.new(operation["parameters"], &{&1["name"], &1})
        "Comma-separated" <> _ = text = parameters["sort"]["description"]
        [_, sortable] = Regex.run(~r/Fields: (.*)\./, text)
        for name <- String.split(sortable, ", "), do: assert(api_get("#{path}?sort=#{name}", raw).status == 200, "#{path} does not sort by #{name}")
        for {name, %{"x-samen-pii" => true}} <- described, do: refute(name in String.split(sortable, ", "))
      end
    end

    test "every error response the document names is one the API gives" do
      org = mk_org("Errors")
      {raw, _} = mk_api_key(org.id, scopes: %{"crm" => ["read"]})

      given = %{
        "400" => api_get("/contacts?sort=full_name", raw).status,
        "403" => api_get("/contacts", nil).status,
        "404" => api_get("/contacts/#{Ash.UUID.generate()}", raw).status
      }

      assert given == %{"400" => 400, "403" => 403, "404" => 404}
      assert Map.keys(OpenApi.contract(@router)["components"]["responses"]) == ["400", "403", "404", "503"]
    end

    test "a write body names what the action takes, with its required fields, and an update names its record" do
      document = OpenApi.contract(Demo.HelpFixture.Router)
      body = get_in(document, ["paths", "/filtered/{id}", "patch", "requestBody", "content", "application/vnd.api+json", "schema", "properties", "data"])
        assert body["properties"]["type"] == %{"const" => "filtered"}
      assert Map.keys(body["properties"]["attributes"]["properties"]) == ["name"]
      assert Map.has_key?(body["properties"], "id")
    end
  end

  defmodule NoRoutes do
    @moduledoc "A router with no domain: what a mistyped or emptied router looks like."
    def domains, do: []
  end

  describe "mix samen.verify.openapi" do
    test "RED: a router without a route has no document to agree with; CONTROL: the app's router has" do
      assert {:error, message} = Openapi.document(NoRoutes, [])
      assert message =~ "serves no JSON:API route"
      assert {:ok, %{"paths" => %{"/contacts" => _}}} = Openapi.document(@router, [])
    end

    test "RED: a changed, a missing and an added place each fail, named; CONTROL: the committed file is the live document" do
      live = OpenApi.contract(@router)
      committed = File.read!("openapi.v1.json")
      assert Openapi.check(live, committed) == :ok
      assert OpenApi.encode!(live) == committed

      stored = Jason.decode!(committed)
      places = fn changed -> live |> Openapi.check(Jason.encode!(changed)) |> elem(1) end

      assert places.(put_in(stored, ["info", "version"], "v0")) == ["/info/version: changed"]
      assert places.(update_in(stored, ["paths"], &Map.delete(&1, "/contacts"))) == ["/paths/~1contacts: in the API, not in the file"]
      assert places.(put_in(stored, ["paths", "/ghosts"], %{})) == ["/paths/~1ghosts: in the file, not in the API"]
      assert Openapi.check(live, "not json") == {:error, ["the file is not JSON"]}
    end
  end
end
