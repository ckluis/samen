defmodule Demo.IdentitySuiteTest do
  @moduledoc """
  The demo uses the framework's Identity on the tables its own mount made (ADR-058). The rows a person or an integration holds are
  written here as SQL, with the column names those tables always had, and are used through the real router and key plug.
  """
  use Demo.ApiCase, async: false

  alias Samen.Auth.SessionResolve
  alias Samen.Scopes.Identity
  alias Samen.Scopes.Identity.{ApiKey, Session}
  alias Samen.Suite.Names

  @far ~U[2099-01-01 00:00:00Z]

  defp digest(raw), do: DemoWeb.Api.KeyAuthPlug.digest(raw)
  defp uuid, do: Ecto.UUID.bingenerate()
  defp bin(id), do: Ecto.UUID.dump!(id)
  defp ids(conn), do: conn |> json() |> Map.fetch!("data") |> Enum.map(& &1["id"]) |> Enum.sort()

  # an organisation with one person, all in SQL: {org, user, membership}, as text ids
  defp stored_person(name, role) do
    {org, user, membership} = {uuid(), uuid(), uuid()}
    Repo.query!("INSERT INTO ido_org (ido_id, ido_name, ido_inserted_at, ido_updated_at) VALUES ($1, $2, now(), now())", [org, name])
    Repo.query!("INSERT INTO usr_user (usr_id, usr_org_id, usr_handle, usr_inserted_at, usr_updated_at) VALUES ($1, $2, $3, now(), now())", [user, org, name])

    Repo.query!(
      "INSERT INTO mbs_membership (mbs_id, mbs_org_id, mbs_user_id, mbs_role, mbs_inserted_at, mbs_updated_at) VALUES ($1, $2, $3, $4, now(), now())",
      [membership, org, user, role]
    )

    for id <- [org, user, membership], do: Ecto.UUID.load!(id)
  end

  defp stored_key([org, _user, membership], scopes, opts \\ []) do
    raw = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Repo.query!(
      """
      INSERT INTO key_api_key (key_id, key_org_id, key_membership_id, key_token_digest, key_plane, key_scopes, key_minter_role, key_expires_at,
        key_revoked_at, key_inserted_at, key_updated_at) VALUES ($1, $2, $3, $4, 'tenant', $5, 'admin', $6, $7, now(), now())
      """,
      [uuid(), bin(org), bin(membership), digest(raw), scopes, @far, opts[:revoked_at]]
    )

    raw
  end

  describe "an API key made on the app's own mount" do
    test "answers after the move with the rights its stored scopes name; a revoked one is refused" do
      [org, user, membership] = person = stored_person("Stored", "admin")
      live = stored_key(person, %{"identity" => ["read"]})
      revoked = stored_key(person, %{"identity" => ["read"]}, revoked_at: ~U[2026-01-01 00:00:00Z])

      assert api_get("/orgs", live) |> ids() == [org]
      assert api_get("/users", live) |> ids() == [user]
      assert api_get("/memberships", live) |> ids() == [membership]

      for path <- ["/orgs", "/users", "/memberships"] do
        refused = api_get(path, revoked)
        refute refused.resp_body =~ org
        assert refused.status in [401, 403] or ids(refused) == []
      end
    end

    test "the scope family is still `identity`: one type of it, another family, and a family named after the framework" do
      [org | _] = person = stored_person("Scoped", "admin")

      assert api_get("/orgs", stored_key(person, %{"identity.org" => ["read"]})) |> ids() == [org]

      for scopes <- [%{"identity.user" => ["read"]}, %{"crm" => ["read"]}, %{"scopes" => ["read"]}, %{"identity" => ["write"]}] do
        assert api_get("/orgs", stored_key(person, scopes)).status == 403, "#{inspect(scopes)} should not read organisations"
      end
    end
  end

  test "a session row keeps its person signed in; a revoked and an expired one do not" do
    credential = uuid()
    Repo.query!("INSERT INTO crd_credential (crd_id, crd_email_bidx, crd_inserted_at, crd_updated_at) VALUES ($1, 'bidx-of-the-suite-test', now(), now())", [credential])

    session = fn raw, expires_at, revoked_at ->
      Repo.query!(
        """
        INSERT INTO ses_session (ses_id, ses_token_digest, ses_credential_id, ses_expires_at, ses_revoked_at, ses_inserted_at, ses_updated_at)
        VALUES ($1, $2, $3, $4, $5, now(), now())
        """,
        [uuid(), Samen.Auth.TokenMint.digest(raw), credential, expires_at, revoked_at]
      )
    end

    session.("session-live", @far, nil)
    session.("session-revoked", @far, ~U[2026-01-01 00:00:00Z])
    session.("session-expired", ~U[2026-01-01 00:00:00Z], nil)

    # the module by the name the app wrote before the move, as the sign-in plug reads it
    assert Names.current(Demo.Identity.Session) == Session
    assert {:ok, %{credential_id: id}} = SessionResolve.resolve(Names.current(Demo.Identity.Session), "session-live")
    assert id == Ecto.UUID.load!(credential)
    assert SessionResolve.resolve(Session, "session-revoked") == :error
    assert SessionResolve.resolve(Session, "session-expired") == :error
  end

  test "two organisations in one table: an admin of each reads their own memberships and never the other's" do
    [operator_org, _, operator_membership] = operator = stored_person("The operator", "admin")
    [tenant_org, _, tenant_membership] = tenant = stored_person("A tenant", "admin")
    scopes = %{"identity" => ["read"]}

    assert api_get("/memberships", stored_key(operator, scopes)) |> ids() == [operator_membership]
    assert api_get("/memberships", stored_key(tenant, scopes)) |> ids() == [tenant_membership]

    refute api_get("/memberships/#{tenant_membership}", stored_key(operator, scopes)).status == 200
    refute api_get("/memberships/#{operator_membership}", stored_key(tenant, scopes)).status == 200
    assert api_get("/memberships/#{tenant_membership}", stored_key(tenant, scopes)).status == 200
    refute operator_org == tenant_org
  end

  test "the API publishes organisations, users and memberships of the suite, and no credential of any kind" do
    published = for resource <- Ash.Domain.Info.resources(Identity), AshJsonApi.Resource.Info.routes(resource) != [], do: resource
    assert Enum.sort(published) == [Identity.Membership, Identity.Org, Identity.User]

    key = stored_key(stored_person("Published", "admin"), %{"all" => ["read"]})
    assert api_get("/orgs", key).status == 200
    for path <- ["/api_keys", "/api-keys", "/sessions", "/credentials", "/invitations", "/auth_tokens"], do: assert(api_get(path, key).status == 404)
  end

  test "the tables keep their names, belong to the framework's step 3, and nothing is left to run" do
    assert Samen.Catalog.table_name(ApiKey) == "key_api_key"
    assert %{adopted_from: Demo.Identity} = Identity.__samen_suite__()
    assert {:ok, %{have: 10, need: 10}} = Samen.Schema.Status.check(Repo)
    refute Code.ensure_loaded?(Demo.Identity)
  end
end
