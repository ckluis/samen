defmodule Samen.Schema.IdentityMoveTest do
  @moduledoc """
  A deployed app moves its own Identity into the framework's suite (`Samen.Schema.V03`, ADR-058), against a database built from
  the migrations a generated app had at the time of ADR-048 (`test/fixtures/old_app_identity`), stamped at version 1. The suite
  under test is `SamenCore.Support.MovedSuites.Identity`, compiled with that app's names; the step is V03's own.

  What people hold keeps its meaning: a session, an API key, a membership and an invitation made by the app's own modules before
  the move are read by the framework's, with the same answer, and each refusal is paired with the case that is allowed.
  """
  use ExUnit.Case, async: false
  use Samen.MaskingCase

  alias Samen.Auth.{OrgActor, SessionCreate, SessionResolve, SessionRevoke, TokenMint}
  alias Samen.Identity.{Invite, Members, SignIn}
  alias Samen.Schema.{AdoptionError, Status, SuiteMove, Version}
  alias Samen.SchemaScratch, as: Scratch
  alias Samen.Scope.ApiKey
  alias Samen.Suite.Names
  alias SamenCore.Support.MovedSuites
  alias SamenCore.Support.MovedSuites.Identity, as: Suite
  alias SamenCore.TestRepo

  @app_migrations Path.expand("../fixtures/old_app_migrations", __DIR__)
  @identity Path.expand("../fixtures/old_app_identity", __DIR__)
  @upgrade_steps 20_261_210_100_000
  @v1 20_300_901_000_000
  @v2 20_300_902_000_000
  @password "correct horse battery staple"

  # V03, for the suite compiled with the old app's names
  defmodule Step do
    @behaviour Samen.Schema.Step
    alias Samen.Schema.{SuiteMove, V03}

    @suites [identity: SamenCore.Support.MovedSuites.Identity]

    defdelegate create_sql(group), to: V03
    defdelegate indexes(group), to: V03
    defdelegate shape(group), to: V03

    def suites, do: @suites
    def tables, do: Enum.flat_map(@suites, fn {_, suite} -> SuiteMove.tables(suite) end)
    def meta, do: V03.meta()
    def up(ctx), do: SuiteMove.up(ctx, @suites, __MODULE__)
    def down(ctx), do: SuiteMove.down(ctx, @suites)
  end

  defmodule Moved do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.IdentityMoveTest.Step]
  end

  defmodule One do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 0, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  defmodule Two do
    use Ecto.Migration
    def up, do: Moved.up(__MODULE__, version: 2, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: Moved.down(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
  end

  # steps D100, D102 and D104 of the upgrade guide, for an app with an Identity of its own
  defmodule Language do
    use Samen.Migration

    def change do
      for name <- ["language", "time_zone"] do
        alter table(:doo_org), do: add(:"doo_#{name}", :text)
        alter table(:dou_user), do: add(:"dou_#{name}", :text)
      end

      alter table(:dou_user), do: add(:dou_new_email, :text)
      alter table(:doo_org), do: add(:doo_suspended_at, :utc_datetime)
    end
  end

  # the module a deployed app has today: Identity mounted under the app's own namespace, on the abbrevs the registry gives it
  defmodule Elixir.Driftwood.Operator do
    use Ash.Domain, validate_config_inclusion?: false

    use Samen.Scopes.Identity,
      otp_app: :samen_core,
      repo: SamenCore.TestRepo,
      namespace: Driftwood.Operator,
      json_api: true,
      abbrevs: %{
        org: "doo", user: "dou", membership: "dom", role: "dor", api_key: "dok", invitation: "don",
        credential: "doc", auth_token: "dot", session: "dos", user_identity: "doi", login_failure: "dol"
      }
  end

  setup_all do
    Scratch.start_all!("identity")
    :ok
  end

  setup do
    previous = Application.get_env(:samen_core, :delivery_env)
    Application.put_env(:samen_core, :delivery_env, :test)
    MovedSuites.run!([Suite])
    Scratch.reset!(catalog?: false)
    Scratch.migrate(repo(), @app_migrations, :up, to_exclusive: 20_260_709_000_000)
    Scratch.migrate(repo(), @identity, :up, to_exclusive: @upgrade_steps)
    Samen.AuditEvent.PartitionManager.ensure_contiguous_partitions(repo(), Date.utc_today(), 1)
    # the old migrations ran in the old release: the catalog names the app's own modules
    for module <- Ash.Domain.Info.resources(Suite) do
      [_, former] = Names.names_of(module)
      q("UPDATE tam_table SET tam_resource = $1 WHERE tam_resource = $2", [former, inspect(module)])
    end

    Scratch.migrate(repo(), [{@v1, One}, {@v1 + 1, Language}])

    # the resources of both namespaces are compiled on the test repo: here it is the scratch database
    before = TestRepo.get_dynamic_repo()
    TestRepo.put_dynamic_repo(Process.whereis(Scratch.Repo))

    on_exit(fn ->
      TestRepo.put_dynamic_repo(before)
      if previous, do: Application.put_env(:samen_core, :delivery_env, previous), else: Application.delete_env(:samen_core, :delivery_env)
    end)
  end

  defp repo, do: Scratch.Repo
  defp q(sql, params \\ []), do: repo().query!(sql, params).rows
  defp upgrade_steps, do: Scratch.migrate(repo(), @identity)
  defp move, do: Scratch.migrate(repo(), [{@v1, One}, {@v1 + 1, Language}, {@v2, Two}])
  defp stamp, do: q("SELECT sch_version FROM samen_schema_version WHERE sch_component = 'samen'")
  defp rows, do: Map.new(Step.tables(), &{&1, q("SELECT to_jsonb(t) FROM #{&1} t ORDER BY 1")})
  defp indexes(shape), do: for({table, %{"indexes" => indexes}} <- shape, {name, _} <- indexes, do: {table, name})

  defp mods(namespace) do
    roles = [:org, :user, :membership, :api_key, :invitation, :credential, :auth_token, :user_identity, :session]
    Map.new(roles, &{&1, Names.resource_module(namespace, &1)}) |> Map.put(:repo, repo())
  end

  defp former, do: mods(Driftwood.Operator)
  defp moved, do: mods(Suite)

  defp account!(name, opts \\ []) do
    email = "#{name}-#{System.unique_integer([:positive])}@example.test"
    attrs = %{email: email, password: @password, org_name: "#{name} Co", first_name: name, last_name: "Lovelace"}
    {:ok, account} = Samen.Identity.AccountCreate.create(attrs, former(), opts)
    Map.put(account, :email, email)
  end

  defp scope(account, org_id, role),
    do: %Samen.Scope{actor: %{id: account.user.id, org_id: org_id, role: role, verified?: true, kind: :tenant, plane: :tenant}}

  defp key!(account, attrs \\ %{}) do
    raw = "key-" <> Base.url_encode64(:crypto.strong_rand_bytes(24))
    inputs = %{org_id: account.org.id, plane: :tenant, scopes: %{"all" => ["read"]}, minter_role: :owner, membership_id: account.membership.id}

    former().api_key
    |> Ash.Changeset.for_create(:create, inputs, authorize?: false)
    |> Ash.Changeset.force_change_attributes(Map.merge(%{token_digest: TokenMint.digest(raw)}, attrs))
    |> Ash.create!()

    raw
  end

  # what the API plug asks: the live row of the key, and the role its membership gives it now
  defp key_role(mods, raw) do
    case mods.api_key |> ApiKey.active_query(TokenMint.digest(raw)) |> Ash.Query.ensure_selected([:org_id]) |> Ash.read!(authorize?: false) do
      [row] ->
        case ApiKey.membership_row(mods.api_key, row.membership_id) do
          {:ok, membership} -> ApiKey.effective_role(row, membership)
          other -> other
        end

      [] ->
        :unknown_key
    end
  end

  defp memberships(mods, actor), do: mods.membership |> Ash.read!(actor: actor.actor) |> Enum.map(& &1.id) |> Enum.sort()

  describe "the tables" do
    test "a database from the old migrations is adopted: its rows are unchanged, and only the missing lookup indexes are added" do
      account = account!("Ada")
      key!(account)
      {:ok, _, _} = SessionCreate.create(former(), account.credential.id)
      upgrade_steps()
      schema = Scratch.everything()
      rows = rows()

      move()

      assert stamp() == [[2]]
      assert rows() == rows
      after_ = Scratch.everything()
      without = fn shape -> Map.new(Map.delete(shape, "samen_schema_version"), fn {table, shape} -> {table, Map.delete(shape, "indexes")} end) end
      assert without.(after_) == without.(schema)
      assert indexes(schema) -- indexes(after_) == []

      assert Enum.sort(indexes(after_) -- indexes(schema)) == [
               {"dok_api_key", "dok_api_key_org_id_idx"},
               {"dom_membership", "dom_membership_org_id_idx"},
               {"don_invitation", "don_invitation_org_id_idx"},
               {"dor_role", "dor_role_org_id_idx"},
               {"dou_user", "dou_user_org_id_idx"}
             ]

      assert %{"identity" => "adopted"} = Version.groups(repo(), "samen")
      assert Version.names(repo(), "samen")[inspect(Suite)]["adopted_from"] == "Driftwood.Operator"
      assert {:ok, %{have: 2, need: 2}} = Status.check(repo(), component: Moved)
    end

    test "the unique digest of an API key and the order of auth tokens are not the step's to add: it refuses, and names them" do
      before = Scratch.everything()
      error = assert_raise AdoptionError, fn -> move() end
      assert error.message =~ "dok_api_key index dok_api_key_token_digest_uidx"
      assert error.message =~ "dot_auth_token column dot_inserted_at"
      assert Scratch.everything() == before

      # POSITIVE CONTROL: after the guide's steps C6 and C12
      upgrade_steps()
      move()
      assert stamp() == [[2]]
    end

    test "a table that lacks a unique index sign-in rests on is refused by name, whichever index it is" do
      upgrade_steps()

      for {table, index, columns} <- [
            {"dos_session", "dos_session_dos_token_digest_index", "dos_token_digest"},
            {"doc_credential", "doc_credential_doc_email_bidx_index", "doc_email_bidx"},
            {"dot_auth_token", "dot_auth_token_dot_token_digest_index", "dot_token_digest"},
            {"dok_api_key", "dok_api_key_token_digest_uidx", "dok_token_digest"},
            {"don_invitation", "don_invitation_don_token_digest_index", "don_token_digest"},
            {"doi_user_identity", "doi_user_identity_doi_provider_doi_provider_uid_index", "doi_provider, doi_provider_uid"},
            {"dol_login_failure", "dol_login_failure_dol_key_kind_dol_key_value_index", "dol_key_kind, dol_key_value"}
          ] do
        q("DROP INDEX #{index}")
        assert_raise AdoptionError, ~r/#{index}/, fn -> move() end
        assert stamp() == [[1]]
        q("CREATE UNIQUE INDEX #{index} ON #{table} (#{columns})")
      end

      # POSITIVE CONTROL: with all of them it moves
      move()
      assert stamp() == [[2]]
    end

    test "the columns of later steps, which the app added itself, are no difference; any other column is, and so is a language every row must have" do
      upgrade_steps()
      q("ALTER TABLE dou_user ADD COLUMN dou_shoe_size TEXT")
      assert_raise AdoptionError, ~r/dou_shoe_size/, fn -> move() end
      q("ALTER TABLE dou_user DROP COLUMN dou_shoe_size")
      q("ALTER TABLE dou_user ALTER COLUMN dou_language SET NOT NULL")
      assert_raise AdoptionError, ~r/dou_language/, fn -> move() end
      assert stamp() == [[1]]

      # POSITIVE CONTROL: the language as step D100 makes it
      q("ALTER TABLE dou_user ALTER COLUMN dou_language DROP NOT NULL")
      move()
      assert stamp() == [[2]]
    end

    test "the unique index of the API keys may carry the name a newer generated app gave it: the move takes it as it is" do
      upgrade_steps()
      q("ALTER INDEX dok_api_key_token_digest_uidx RENAME TO dok_api_key_dok_token_digest_index")
      raw = key!(account!("Ada"))
      schema = Scratch.everything()

      move()

      assert stamp() == [[2]]
      assert key_role(moved(), raw) == {:ok, :owner}
      # nothing but the lookup indexes is new, and the index of the digest is the one it was
      added = indexes(Scratch.everything()) -- indexes(schema)
      assert Enum.all?(added, fn {_table, name} -> String.ends_with?(name, "_org_id_idx") end)
      assert {"dok_api_key", "dok_api_key_dok_token_digest_index"} in indexes(Scratch.everything())
      refute {"dok_api_key", "dok_api_key_token_digest_uidx"} in indexes(Scratch.everything())
    end

    test "an index under that other name that is not unique, or on other columns or some rows only, does not count" do
      upgrade_steps()
      q("DROP INDEX dok_api_key_token_digest_uidx")
      other = "dok_api_key_dok_token_digest_index"

      for sql <- [
            "CREATE INDEX #{other} ON dok_api_key (dok_token_digest)",
            "CREATE UNIQUE INDEX #{other} ON dok_api_key (dok_org_id, dok_token_digest)",
            "CREATE UNIQUE INDEX #{other} ON dok_api_key (dok_token_digest) WHERE dok_revoked_at IS NULL"
          ] do
        q(sql)
        assert_raise AdoptionError, ~r/#{other}/, fn -> move() end
        assert stamp() == [[1]]
        q("DROP INDEX #{other}")
      end

      # a third name is not one the step knows
      q("CREATE UNIQUE INDEX dok_digest ON dok_api_key (dok_token_digest)")
      assert_raise AdoptionError, ~r/dok_api_key_token_digest_uidx/, fn -> move() end

      # POSITIVE CONTROL: the same name on the same column, unique
      q("ALTER INDEX dok_digest RENAME TO #{other}")
      move()
      assert stamp() == [[2]]
    end

    test "rolling back keeps every table, row and index, and the app's own modules read them" do
      upgrade_steps()
      account = account!("Ada")
      raw = key!(account)
      row = q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s")
      move()
      rows = rows()
      Ecto.Migrator.run(repo(), [{@v1, One}, {@v2, Two}], :down, step: 1, log: false, migration_lock: false)

      assert rows() == rows
      assert q("SELECT to_jsonb(s) - 'sch_updated_at' FROM samen_schema_version s") == row
      assert [["Driftwood.Operator.Session"]] = q("SELECT tam_resource FROM tam_table WHERE tam_table_name = 'dos_session'")
      assert key_role(former(), raw) == {:ok, :owner}
    end
  end

  test "a resource of the suite is the one the app's own mount defined: the same fields, actions and rules" do
    described = fn module ->
      text = fn term -> term |> inspect(limit: :infinity, printable_limit: :infinity) |> String.replace(["SamenCore.Support.MovedSuites.Identity", "Driftwood.Operator"], "Suite") end
      attributes = for attribute <- Ash.Resource.Info.attributes(module), do: {attribute.name, attribute.type, attribute.source, attribute.allow_nil?, attribute.public?}
      actions = for action <- Ash.Resource.Info.actions(module), do: {action.name, action.type, action.primary?, Map.get(action, :accept)}
      rules = for policy <- Ash.Policy.Info.policies(module), do: {text.(policy.condition), for(check <- policy.policies, do: {check.type, text.(check.check)})}
      %{attributes: attributes, actions: actions, rules: rules}
    end

    for module <- Ash.Domain.Info.resources(Suite) do
      former = Module.concat(Driftwood.Operator, module |> Module.split() |> List.last())
      assert described.(module) == described.(former)
      assert %{attributes: [_ | _], actions: [_ | _], rules: [_ | _]} = described.(module)
    end
  end

  describe "what was issued before the move" do
    setup do
      upgrade_steps()
      %{account: account!("Ada")}
    end

    test "a session still signs in, a revoked and an expired one still do not", %{account: account} do
      {:ok, live, live_raw} = SessionCreate.create(former(), account.credential.id)
      {:ok, revoked, revoked_raw} = SessionCreate.create(former(), account.credential.id)
      {:ok, _} = SessionRevoke.revoke_one(former().session, revoked.id, account.credential.id)
      {:ok, _, expired_raw} = SessionCreate.create(former(), account.credential.id, ttl_seconds: -60)

      move()

      assert {:ok, %{id: id, credential_id: credential_id}} = SessionResolve.resolve(moved().session, live_raw)
      assert {id, credential_id} == {live.id, account.credential.id}
      assert SessionResolve.resolve(moved().session, revoked_raw) == :error
      assert SessionResolve.resolve(moved().session, expired_raw) == :error

      # ending it through the framework ends it for the release that still runs beside it
      {:ok, _} = SessionRevoke.revoke_one(moved().session, live.id, account.credential.id)
      assert SessionResolve.resolve(former().session, live_raw) == :error
    end

    test "the password still opens the account, a wrong one does not", %{account: account} do
      move()
      assert {:ok, %{id: id}} = SignIn.authenticate(account.email, @password, moved())
      assert id == account.credential.id
      assert {:error, _} = SignIn.authenticate(account.email, "another password entirely", moved())
    end

    test "an API key still answers with its role, and a revoked, an expired and an unknown one do not", %{account: account} do
      live = key!(account)
      revoked = key!(account, %{revoked_at: DateTime.utc_now() |> DateTime.truncate(:second)})
      expired = key!(account, %{expires_at: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)})

      move()

      assert key_role(moved(), live) == {:ok, :owner}
      assert key_role(moved(), revoked) == :unknown_key
      assert key_role(moved(), expired) == :unknown_key
      assert key_role(moved(), "key-of-nobody") == :unknown_key
    end

    test "the scopes of a key keep the name of the app's former domain", %{account: _} do
      assert ApiKey.family(moved().org) == ApiKey.family(former().org)
      assert ApiKey.family(moved().org) == "operator"
      # POSITIVE CONTROL: an app that adopted nothing uses the framework's own name
      assert ApiKey.family(Samen.Scopes.Identity.Org) == "identity"
    end
  end

  describe "memberships" do
    setup do
      upgrade_steps()
      host = account!("Host")
      %{host: host, member: account!("Member", into: %{org: host.org, role: :member}), other: account!("Other")}
    end

    test "a suspended membership counts for nothing, in a page and with a key", %{host: host, member: member} do
      raw = key!(%{member | org: host.org}, %{minter_role: :member})
      active = OrgActor.resolve(former(), member.credential.id, host.org.id)
      assert {:ok, %{role: :member}} = active

      member.membership |> Ash.Changeset.for_update(:update, %{status: "suspended"}, authorize?: false) |> Ash.update!()
      move()

      assert OrgActor.resolve(moved(), member.credential.id, host.org.id) == :error
      assert key_role(moved(), raw) == :error

      # POSITIVE CONTROL: made active again through the framework
      moved().membership |> Ash.get!(member.membership.id, authorize?: false) |> Ash.Changeset.for_update(:update, %{status: "active"}, authorize?: false) |> Ash.update!()
      assert OrgActor.resolve(moved(), member.credential.id, host.org.id) == active
      assert key_role(moved(), raw) == {:ok, :member}
    end

    test "a removed member stays out, and an invitation brings the same membership back", %{host: host, member: member} do
      assert {:ok, _} = Members.remove(former(), scope(host, host.org.id, :owner), member.membership.id, :member)
      move()
      assert OrgActor.resolve(moved(), member.credential.id, host.org.id) == :error

      {:ok, _, raw} = Invite.create(moved(), scope(host, host.org.id, :owner), %{email: member.email, role: :viewer})
      assert {:ok, _} = Invite.accept(moved(), raw)
      assert {:ok, %{role: :viewer}} = OrgActor.resolve(moved(), member.credential.id, host.org.id)

      assert [[id, "active"]] = q("SELECT dom_id::text, dom_status FROM dom_membership WHERE dom_user_id = $1", [Ecto.UUID.dump!(member.user.id)])
      assert id == member.membership.id
    end

    test "an invitation sent before the move is accepted after it, once", %{host: host} do
      {:ok, _, raw} = Invite.create(former(), scope(host, host.org.id, :owner), %{email: "new@example.test", role: :member})
      move()
      assert {:ok, _} = Invite.accept(moved(), raw, password: @password)
      assert {:error, _} = Invite.accept(moved(), raw, password: @password)
      assert {:ok, %{id: credential_id}} = SignIn.authenticate("new@example.test", @password, moved())
      assert {:ok, %{role: :member}} = OrgActor.resolve(moved(), credential_id, host.org.id)
    end

    test "two organisations in one table read only their own memberships, whatever the role", %{host: host, member: member, other: other} do
      move()
      assert memberships(moved(), scope(host, host.org.id, :owner)) == Enum.sort([host.membership.id, member.membership.id])
      assert memberships(moved(), scope(other, other.org.id, :owner)) == [other.membership.id]

      # and none can be changed from the other organisation
      row = Ash.get!(moved().membership, member.membership.id, authorize?: false)
      change = fn scope -> row |> Ash.Changeset.for_update(:update, %{role: :viewer}, actor: scope.actor) |> Ash.update() end
      assert {:error, _} = change.(scope(other, other.org.id, :owner))
      assert {:ok, %{role: :viewer}} = change.(scope(host, host.org.id, :owner))
    end
  end

  describe "protected fields written before the move" do
    setup do
      upgrade_steps()
      account = account!("Ada")
      move()
      user = moved().user |> Ash.get!(account.user.id, authorize?: false) |> Ash.load!([:full_name, :emails], authorize?: false)
      %{account: account, user: user}
    end

    test "the tenant plane reads them clear, the operator plane masked, and the table holds tokens", %{account: account, user: user} do
      tenant = resolve_on_plane(user, moved().user, :tenant, repo: repo())
      operator = resolve_on_plane(user, moved().user, :operator, repo: repo())

      assert %{"first" => "Ada"} = Jason.decode!(tenant.full_name)
      assert_leak_detected!(inspect(tenant.emails), account.email)
      assert_plane_masked!(operator.full_name, "Ada")
      assert_plane_masked!(operator.emails, account.email)

      assert [[name, emails]] = q("SELECT dou_full_name, dou_emails FROM dou_user WHERE dou_id = $1", [Ecto.UUID.dump!(account.user.id)])
      for value <- [name, emails], do: Samen.VaultTokenAssert.assert_vault_token(inspect(value))
    end

    test "erasing the person erases what the framework's modules read", %{account: account, user: user} do
      # POSITIVE CONTROL: before it, the address is read
      assert inspect(resolve_on_plane(user, moved().user, :tenant, repo: repo()).emails) =~ account.email

      # the old app has no rollup table
      assert {:ok, _} = Samen.Erasure.shred(account.user.id, repo: repo(), specs: [])
      erased = resolve_on_plane(user, moved().user, :tenant, repo: repo())
      refute inspect(erased.emails) =~ account.email
    end
  end
end
