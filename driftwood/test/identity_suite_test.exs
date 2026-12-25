defmodule Driftwood.IdentitySuiteTest do
  @moduledoc """
  Driftwood uses the framework's Identity on the `do*` tables its operator mount made (ADR-058), and goes on naming `Driftwood.Operator` in
  its router. The rows people and integrations hold are written here as SQL, with the column names those tables always had, and are
  used through the real key plug and session lookup.
  """
  use Driftwood.ApiCase, async: false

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
    Repo.query!("INSERT INTO dou_user (dou_id, dou_org_id, dou_handle, dou_inserted_at, dou_updated_at) VALUES ($1, $2, 'stored', now(), now())", [user, org])

    Repo.query!(
      "INSERT INTO dom_membership (dom_id, dom_org_id, dom_user_id, dom_role, dom_status, dom_inserted_at, dom_updated_at) VALUES ($1, $2, $3, $4, 'active', now(), now())",
      [membership, org, user, role]
    )

    {org, user, membership}
  end

  test "it starts with the abbrevs its tables have, and refuses to when the database recorded another one" do
    assert {:ok, %{have: 4, need: 4}} = Status.check(Repo)

    Repo.query!("UPDATE samen_schema_version SET sch_names = jsonb_set(sch_names, '{Samen.Scopes.Identity,prefixes,session}', '\"zzz\"') WHERE sch_component = 'samen'")
    assert {:error, reason} = Status.check(Repo)
    assert inspect(reason) =~ "zzz"
    assert inspect(reason) =~ "dos"
  end

  test "a mount that names the operator domain serves the framework's Identity and Billing and the app's own Support" do
    mount = Mount.new(:settings, Driftwood.Operator, Repo)

    assert Mount.resource(mount, Session) == Identity.Session
    assert Mount.resource(mount, Plan) == Samen.Scopes.Billing.Plan
    assert Mount.serves?(mount, Identity.User)
    assert Mount.serves?(mount, Driftwood.Operator.Ticket)
    refute Mount.serves?(mount, Samen.Scopes.Primitives.File)

    assert Samen.Catalog.table_name(Identity.Session) == "dos_session"
    refute Code.ensure_loaded?(Driftwood.Operator.Session)
  end

  test "a session row keeps its person signed in; a revoked and an expired one do not" do
    credential = uuid()
    Repo.query!("INSERT INTO doc_credential (doc_id, doc_email_bidx, doc_inserted_at, doc_updated_at) VALUES ($1, 'bidx-of-the-suite-test', now(), now())", [credential])

    for {raw, expires_at, revoked_at} <- [{"live", @far, nil}, {"revoked", @far, @past}, {"expired", @past, nil}] do
      Repo.query!(
        """
        INSERT INTO dos_session (dos_id, dos_token_digest, dos_credential_id, dos_expires_at, dos_revoked_at, dos_inserted_at, dos_updated_at)
        VALUES ($1, $2, $3, $4, $5, now(), now())
        """,
        [uuid(), Samen.Auth.TokenMint.digest(raw), credential, expires_at, revoked_at]
      )
    end

    session = Names.current(Driftwood.Operator.Session)
    assert {:ok, %{credential_id: id}} = SessionResolve.resolve(session, "live")
    assert id == Ecto.UUID.load!(credential)
    assert SessionResolve.resolve(session, "revoked") == :error
    assert SessionResolve.resolve(session, "expired") == :error
  end

  test "a key of the freight API answers while the stored membership of its minter is active, and not after it is suspended" do
    {org, user, membership} = stored_member("admin")
    driver = mk_driver(Ecto.UUID.load!(org))
    raw = "sk_" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    Driftwood.Freight.ApiKey
    |> Ash.Changeset.for_create(:create, %{plane: :tenant, scopes: %{"freight" => ["read"]}, minter_role: :admin, minter_user_id: Ecto.UUID.load!(user), org_id: Ecto.UUID.load!(org)})
    |> Ash.Changeset.force_change_attribute(:token_digest, DriftwoodWeb.Api.KeyAuthPlug.digest(raw))
    |> Ash.create!(authorize?: false)

    assert [%{"id" => id}] = api_get("/drivers", raw) |> json() |> Map.fetch!("data")
    assert id == driver.id

    Repo.query!("UPDATE dom_membership SET dom_status = 'suspended' WHERE dom_id = $1", [membership])
    refute api_get("/drivers", raw).resp_body =~ driver.id
  end
end
