defmodule PawChart.IdentitySuiteTest do
  @moduledoc """
  PawChart uses the framework's Identity on the `po*` tables its operator mount made (ADR-058), and goes on naming `PawChart.Operator` in
  its router. The rows people and integrations hold are written here as SQL, with the column names those tables always had, and are
  used through the real key plug and session lookup.
  """
  use PawChart.ApiCase, async: false

  alias Samen.Auth.SessionResolve
  alias Samen.Schema.Status
  alias Samen.Scopes.Identity
  alias Samen.Suite.Names
  alias Samen.Web.Mount

  @far ~U[2099-01-01 00:00:00Z]
  @past ~U[2026-01-01 00:00:00Z]

  defp uuid, do: Ecto.UUID.bingenerate()

  # a person with an active membership, in SQL, as `{org, user, membership}`
  defp stored_member(role) do
    {org, user, membership} = {uuid(), uuid(), uuid()}
    Repo.query!("INSERT INTO pou_user (pou_id, pou_org_id, pou_handle, pou_inserted_at, pou_updated_at) VALUES ($1, $2, 'stored', now(), now())", [user, org])

    Repo.query!(
      "INSERT INTO pom_membership (pom_id, pom_org_id, pom_user_id, pom_role, pom_status, pom_inserted_at, pom_updated_at) VALUES ($1, $2, $3, $4, 'active', now(), now())",
      [membership, org, user, role]
    )

    {org, user, membership}
  end

  test "it starts with the abbrevs its tables have, and refuses to when the database recorded another one" do
    assert {:ok, %{have: 4, need: 4}} = Status.check(Repo)

    Repo.query!("UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, '{Samen.Scopes.Identity,prefixes,session}', '\"zzz\"') WHERE sch_component = 'samen'")
    assert {:error, reason} = Status.check(Repo)
    assert inspect(reason) =~ "zzz"
    assert inspect(reason) =~ "pos"
  end

  test "a mount that names the operator domain serves the framework's Identity and Billing and the app's own Support" do
    mount = Mount.new(:settings, PawChart.Operator, Repo)

    assert Mount.resource(mount, Session) == Identity.Session
    assert Mount.resource(mount, Plan) == Samen.Scopes.Billing.Plan
    assert Mount.serves?(mount, Identity.User)
    assert Mount.serves?(mount, PawChart.Operator.Ticket)
    refute Mount.serves?(mount, Samen.Scopes.Primitives.File)

    assert Samen.Catalog.table_name(Identity.Session) == "pos_session"
    refute Code.ensure_loaded?(PawChart.Operator.Session)
  end

  test "a session row keeps its person signed in; a revoked and an expired one do not" do
    credential = uuid()
    Repo.query!("INSERT INTO poc_credential (poc_id, poc_email_bidx, poc_inserted_at, poc_updated_at) VALUES ($1, 'bidx-of-the-suite-test', now(), now())", [credential])

    for {raw, expires_at, revoked_at} <- [{"live", @far, nil}, {"revoked", @far, @past}, {"expired", @past, nil}] do
      Repo.query!(
        """
        INSERT INTO pos_session (pos_id, pos_token_digest, pos_credential_id, pos_expires_at, pos_revoked_at, pos_inserted_at, pos_updated_at)
        VALUES ($1, $2, $3, $4, $5, now(), now())
        """,
        [uuid(), Samen.Auth.TokenMint.digest(raw), credential, expires_at, revoked_at]
      )
    end

    session = Names.current(PawChart.Operator.Session)
    assert {:ok, %{credential_id: id}} = SessionResolve.resolve(session, "live")
    assert id == Ecto.UUID.load!(credential)
    assert SessionResolve.resolve(session, "revoked") == :error
    assert SessionResolve.resolve(session, "expired") == :error
  end

  test "an API key row answers with the rights its stored scopes name; a revoked one and another scope do not" do
    {org, _user, membership} = stored_member("admin")
    company = mk_company(Ecto.UUID.load!(org))

    key = fn scopes, revoked_at ->
      raw = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      Repo.query!(
        """
        INSERT INTO pok_api_key (pok_id, pok_org_id, pok_membership_id, pok_token_digest, pok_plane, pok_scopes, pok_minter_role, pok_expires_at,
          pok_revoked_at, pok_inserted_at, pok_updated_at) VALUES ($1, $2, $3, $4, 'tenant', $5, 'admin', $6, $7, now(), now())
        """,
        [uuid(), org, membership, PawChartWeb.Api.KeyAuthPlug.digest(raw), scopes, @far, revoked_at]
      )

      raw
    end

    assert api_get("/companies", key.(%{"crm" => ["read"]}, nil)).resp_body =~ company.id
    refute api_get("/companies", key.(%{"crm" => ["read"]}, @past)).resp_body =~ company.id
    assert api_get("/companies", key.(%{"operator" => ["read"]}, nil)).status == 403
  end

  test "the Identity tables have the defaults and the NOT NULLs of the framework's definition" do
    [org, credential] = [uuid(), uuid()]
    Repo.query!("INSERT INTO poo_org (poo_id, poo_name, poo_inserted_at, poo_updated_at) VALUES ($1, 'A clinic', now(), now())", [org])
    assert %{rows: [["free"]]} = Repo.query!("SELECT poo_plan FROM poo_org WHERE poo_id = $1", [org])

    Repo.query!("INSERT INTO poc_credential (poc_id, poc_email_bidx, poc_inserted_at, poc_updated_at) VALUES ($1, 'bidx', now(), now())", [credential])
    session = "INSERT INTO pos_session (pos_id, pos_credential_id, pos_token_digest, pos_expires_at, pos_inserted_at, pos_updated_at) VALUES ($1, $2, $3, $4, now(), now())"
    assert {:ok, _} = Repo.query(session, [uuid(), credential, "digest", @far])
    assert {:error, %{postgres: %{code: :not_null_violation, column: "pos_expires_at"}}} = Repo.query(session, [uuid(), credential, "other", nil])
  end
end
