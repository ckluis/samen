defmodule PawChart.ApiCase do
  @moduledoc """
  Helpers for the clinic's public API tests: seed CRM rows and API keys of both classes, and drive the real host router
  (`/api/v1`, `/api/help`, `/mcp`) with a bearer key.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      import Plug.Conn
      import PawChart.ApiCase
      alias PawChart.Repo
    end
  end

  setup do
    Samen.TestSandbox.shared!(PawChart.Repo)
    Samen.AI.Mcp.RateLimit.reset()
    :ok
  end

  def mk_org, do: Ecto.UUID.generate()

  def mk_company(org_id, attrs \\ %{}) do
    Samen.Scopes.Crm.Company
    |> Ash.Changeset.for_create(:create, Map.merge(%{org_id: org_id, name: "Aurora Referral Vets"}, attrs))
    |> Ash.create!(authorize?: false)
  end

  @doc "A person with vault-routed name, email and phone."
  def mk_person(org_id, attrs \\ %{}) do
    base = %{
      org_id: org_id,
      display_name: "Front desk",
      full_name: %{first: "Rosa", last: "Reyes"},
      emails: ["rosa@example.com"],
      phones: ["+15550100"]
    }

    Samen.Scopes.Crm.Person
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.create!(authorize?: false)
  end

  @doc """
  A key bound to a real membership, as `{raw, row}`. `:plane`, `:scopes`, `:minter_role`, `:membership_role` and
  `:membership_status` shape it; scopes outside the grammar are seeded, as a row stored before they were checked.
  """
  def mk_api_key(org_id, opts \\ []) do
    minter_role = Keyword.get(opts, :minter_role, :admin)
    scopes = Keyword.get(opts, :scopes, %{"crm" => ["read"]})
    raw = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    user =
      Samen.Scopes.Identity.User
      |> Ash.Changeset.for_create(:create, %{org_id: org_id, handle: "minter-#{System.unique_integer([:positive])}"})
      |> Ash.create!(authorize?: false)

    membership =
      Samen.Scopes.Identity.Membership
      |> Ash.Changeset.for_create(:create, %{
        org_id: org_id,
        user_id: user.id,
        role: Keyword.get(opts, :membership_role, minter_role),
        status: Keyword.get(opts, :membership_status, "active")
      })
      |> Ash.create!(authorize?: false)

    attrs = %{
      org_id: org_id,
      membership_id: membership.id,
      plane: Keyword.get(opts, :plane, :tenant),
      scopes: scopes,
      minter_role: minter_role
    }

    digest = PawChartWeb.Api.KeyAuthPlug.digest(raw)

    row =
      if Samen.Scope.ApiKey.Grammar.validate(scopes) == :ok do
        Samen.Scopes.Identity.ApiKey
        |> Ash.Changeset.for_create(:create, attrs)
        |> Ash.Changeset.force_change_attribute(:token_digest, digest)
        |> Ash.create!(authorize?: false)
      else
        Ash.Seed.seed!(Samen.Scopes.Identity.ApiKey, Map.put(attrs, :token_digest, digest))
      end

    {raw, row}
  end

  @doc "GET `path` (`/api/v1/...`, `/api/help...`) through the host router, with a bearer `key` when given."
  def http_get(path, key \\ nil) do
    conn = Plug.Test.conn(:get, path) |> Plug.Conn.put_req_header("accept", "application/vnd.api+json")
    conn = if key, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key), else: conn
    PawChartWeb.Router.call(conn, PawChartWeb.Router.init([]))
  end

  @doc "GET `/api/v1<path>`."
  def api_get(path, key \\ nil), do: http_get("/api/v1" <> path, key)

  @doc "POST one JSON-RPC request to `/mcp` through the host router."
  def mcp_post(body, key \\ nil, headers \\ []) do
    conn =
      Plug.Test.conn(:post, "/mcp", if(is_binary(body), do: body, else: Jason.encode!(body)))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("accept", "application/json")

    conn = if key, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key), else: conn
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    PawChartWeb.Router.call(conn, PawChartWeb.Router.init([]))
  end

  @doc "The JSON-RPC `result` of one `/mcp` request that must answer 200."
  def mcp_result(method, params, key) do
    %{status: 200} = conn = mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}, key)
    json(conn)["result"]
  end

  @doc "The actor the key plug builds for `raw` (`nil` when it builds none)."
  def key_actor(raw) do
    Plug.Test.conn(:get, "/")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> raw)
    |> PawChartWeb.Api.KeyAuthPlug.call([])
    |> Ash.PlugHelpers.get_actor()
  end

  def json(conn), do: Jason.decode!(conn.resp_body)
end
