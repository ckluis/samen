defmodule PawChart.ApiExternalSurfaceTest do
  @moduledoc """
  The clinic's public JSON:API over HTTP: the two key classes, the organization boundary, the key's scopes, the field
  allowlist, and `/api/help`. Every refusal has a control.
  """
  use PawChart.ApiCase, async: false
  use Samen.MaskingCase

  @types ~w(attachment company feedback opportunity person pipeline)
  @canaries ["Zxcanaryfirst", "Zxcanarylast", "zxcanary@example.com", "+15559990001"]

  defp canary_person(org) do
    mk_person(org, %{
      display_name: "Canary",
      full_name: %{first: "Zxcanaryfirst", last: "Zxcanarylast"},
      emails: ["zxcanary@example.com"],
      phones: ["+15559990001"]
    })
  end

  defp names(conn), do: for(row <- json(conn)["data"], do: row["attributes"]["name"])

  test "RED: an org-B key never reads org-A's companies; CONTROL: the org-A key does" do
    {org_a, org_b} = {mk_org(), mk_org()}
    company = mk_company(org_a)
    mk_company(org_b, %{name: "Borealis Labs"})
    {a, _} = mk_api_key(org_a)
    {b, _} = mk_api_key(org_b)

    assert names(api_get("/companies", a)) == ["Aurora Referral Vets"]
    assert api_get("/companies/#{company.id}", a).status == 200

    assert names(api_get("/companies", b)) == ["Borealis Labs"]
    assert api_get("/companies/#{company.id}", b).status == 404
  end

  test "RED: no key, a forged key and a suspended minter's key read nothing; CONTROL: a good key reads" do
    org = mk_org()
    mk_company(org)
    {good, _} = mk_api_key(org)
    {suspended, _} = mk_api_key(org, membership_status: "suspended")

    assert names(api_get("/companies", good)) == ["Aurora Referral Vets"]

    for key <- [nil, "forged-token", suspended] do
      conn = api_get("/companies", key)
      refute conn.resp_body =~ "Aurora Referral Vets"
      assert http_get("/api/help", key).status == 401
    end
  end

  test "RED: a key without the family's scope is 403 with the hint; CONTROL: the family, the type and `all` read" do
    org = mk_org()
    mk_company(org)
    {other, _} = mk_api_key(org, scopes: %{"billing" => ["read"]})

    refused = api_get("/companies", other)
    assert refused.status == 403
    assert [%{"meta" => %{"_hint" => hint}}] = json(refused)["errors"]
    assert hint =~ "GET /api/help"

    for scopes <- [%{"crm" => ["read"]}, %{"crm.company" => ["read"]}, %{"all" => ["read"]}] do
      {raw, _} = mk_api_key(org, scopes: scopes)
      assert api_get("/companies", raw).status == 200
    end
  end

  test "RED: `notes`, `custom` and `org_id` are absent from a company; CONTROL: its allowlisted fields are present" do
    org = mk_org()
    mk_company(org, %{notes: "private-note-zx", industry: "veterinary"})
    {raw, _} = mk_api_key(org)

    conn = api_get("/companies", raw)
    assert [%{"attributes" => attributes}] = json(conn)["data"]
    assert attributes["industry"] == "veterinary"
    for field <- ~w(notes custom org_id), do: refute(Map.has_key?(attributes, field))
    refute conn.resp_body =~ "private-note-zx"
  end

  test "RED: a filter the list does not take answers 400; CONTROL: the same address without it answers 200" do
    org = mk_org()
    mk_company(org)
    {raw, _} = mk_api_key(org)

    refused = api_get("/companies?filter[name]=Nobody", raw)
    assert refused.status == 400
    assert [%{"code" => "invalid_filter"}] = json(refused)["errors"]
    refute refused.resp_body =~ "Aurora Referral Vets"
    assert names(api_get("/companies", raw)) == ["Aurora Referral Vets"]
  end

  test "RED: no write is routed; CONTROL: the same path answers a read" do
    org = mk_org()
    {raw, _} = mk_api_key(org, scopes: %{"all" => ["read", "write"]}, minter_role: :owner)

    write =
      Plug.Test.conn(:post, "/api/v1/companies", Jason.encode!(%{"data" => %{"type" => "company", "attributes" => %{"name" => "x"}}}))
      |> put_req_header("content-type", "application/vnd.api+json")
      |> put_req_header("accept", "application/vnd.api+json")
      |> put_req_header("authorization", "Bearer " <> raw)
      |> then(&PawChartWeb.Router.call(&1, PawChartWeb.Router.init([])))

    assert write.status == 404
    assert api_get("/companies", raw).status == 200
    assert json(api_get("/companies", raw))["data"] == []
  end

  describe "a person's vault-routed fields" do
    test "GREEN: a tenant key reads its own organization's person in clear, no vault token" do
      org = mk_org()
      canary_person(org)
      {raw, _} = mk_api_key(org, plane: :tenant)

      body = api_get("/people", raw).resp_body
      for canary <- @canaries, do: assert(body =~ canary)
      Samen.VaultTokenAssert.refute_vault_token(body, "a vault token reached the API")
    end

    test "RED: an operator key gets no plaintext and no token; TWIN: the scan catches a leak" do
      org = mk_org()
      canary_person(org)
      {raw, _} = mk_api_key(org, plane: :operator)

      conn = api_get("/people", raw)
      assert [%{"attributes" => attributes}] = json(conn)["data"]
      assert attributes["display_name"] == "Canary"
      for field <- ~w(full_name emails phones), do: refute(Map.has_key?(attributes, field))
      for canary <- @canaries, do: refute(conn.resp_body =~ canary)
      Samen.VaultTokenAssert.refute_vault_token(conn.resp_body, "a vault token reached the API")

      assert_leak_detected!(conn.resp_body <> hd(@canaries), hd(@canaries))
    end
  end

  test "RED: a program sends feedback about the app and a key without the scope does not; CONTROL: it is listed with the text in clear" do
    org = mk_org()
    {raw, _} = mk_api_key(org, scopes: %{"support.feedback" => ["read", "write"]})
    {other, _} = mk_api_key(org, scopes: %{"crm" => ["read", "write"]})

    start_supervised!(PawChartWeb.Endpoint)

    send! = fn key ->
      Plug.Test.conn(:post, "/api/v1/feedback", Jason.encode!(%{data: %{type: "feedback", attributes: %{kind: "wrong", surface: "/patients", body: "Zxcanaryfirst is missing"}}}))
      |> Plug.Conn.put_req_header("content-type", "application/vnd.api+json")
      |> Plug.Conn.put_req_header("accept", "application/vnd.api+json")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> key)
      # the app's own endpoint: its parsers read the body before the API does
      |> PawChartWeb.Endpoint.call(PawChartWeb.Endpoint.init([]))
    end

    assert send!.(other).status == 403
    assert send!.(raw).status == 201
    assert api_get("/feedback", other).status == 403
    assert [%{"body" => "Zxcanaryfirst is missing", "surface" => "/patients", "source" => "agent"}] = Enum.map(json(api_get("/feedback", raw))["data"], & &1["attributes"])
  end

  describe "/api/help" do
    test "an all-scoped key's help types are exactly the contract's types" do
      {raw, _} = mk_api_key(mk_org(), scopes: %{"all" => ["read"]})
      contract = "api_contract.v1.json" |> File.read!() |> Jason.decode!()

      assert Enum.map(contract["resources"], & &1["type"]) |> Enum.sort() == @types
      assert Enum.map(json(http_get("/api/help", raw))["resources"], & &1["type"]) == @types
    end

    test "RED: a hidden type and an unknown one are the same 404; CONTROL: the granted type answers" do
      {raw, _} = mk_api_key(mk_org(), scopes: %{"crm.company" => ["read"]})

      hidden = http_get("/api/help/person", raw)
      unknown = http_get("/api/help/nope", raw)
      assert hidden.status == 404
      assert hidden.resp_body == unknown.resp_body
      assert json(http_get("/api/help/company", raw))["type"] == "company"
    end
  end

  test "RED: a key lookup that FAILED is 503 with Retry-After, reported once; CONTROL: healthy is 200" do
    org = mk_org()
    {raw, _} = mk_api_key(org)
    assert api_get("/companies", raw).status == 200

    for {resource, name} <- [
          {Samen.Scopes.Identity.Membership, "pawchart_api_key_membership_load"},
          {Samen.Scopes.Identity.ApiKey, "pawchart_api_key_lookup"}
        ] do
      table = AshPostgres.DataLayer.Info.table(resource)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE #{table} RENAME TO #{table}_broken", [])
          send(self(), {:conn, api_get("/companies", raw)})
          Ecto.Adapters.SQL.query!(Repo, "ALTER TABLE #{table}_broken RENAME TO #{table}", [])
        end)

      assert_received {:conn, conn}
      assert conn.status == 503
      assert [_] = get_resp_header(conn, "retry-after")
      assert length(Regex.scan(~r/read=#{name}\b/, log)) == 1
      refute log =~ raw
    end
  end

  test "a request stamps the key's last_used_at; CONTROL: a key never used has none" do
    org = mk_org()
    {raw, row} = mk_api_key(org)
    {_unused, other} = mk_api_key(org)
    api_get("/companies", raw)

    stamp = fn id -> Ash.get!(Samen.Scopes.Identity.ApiKey, id, authorize?: false, load: [], reuse_values?: false).last_used_at end
    assert %DateTime{} = stamp.(row.id)
    assert stamp.(other.id) == nil
  end
end
