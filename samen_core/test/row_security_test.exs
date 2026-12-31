defmodule Samen.RowSecurityTest do
  @moduledoc """
  The second lock (ADR-066) from the switch to the statement: what a named process gets, what an unnamed one gets, that the
  switch off changes nothing, that a start is refused where the lock would not hold, and that `Proof` finds each way it can be
  open. The tables are made in the test's own transaction, with a user Postgres binds.
  """
  # a suite that runs with the lock on (SAMEN_ROW_SECURITY=1) names the rows of every test process
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Samen.RowSecurity
  alias Samen.RowSecurity.{Check, Jobs, Migration, Owner, Proof}
  alias SamenCore.TestRepo, as: Repo

  @moduletag skip: System.get_env("SAMEN_ROW_SECURITY") == "1"

  defmodule PlainRepo do
    @moduledoc false
    defdelegate query!(sql), to: SamenCore.TestRepo
  end

  defmodule Org do
    @moduledoc false
    use Ash.Resource, domain: Samen.RowSecurityTest.Domain, data_layer: AshPostgres.DataLayer, authorizers: [Ash.Policy.Authorizer]

    postgres do
      table("zrc_org")
      repo(SamenCore.TestRepo)
    end

    attributes do
      uuid_primary_key(:id, source: :zrc_id)
      attribute(:org_id, :uuid, source: :zrc_org_id)
    end

    policies do
      policy always() do
        authorize_if(Samen.Policy.OrgIsSelf)
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Samen.RowSecurityTest.Org)
    end
  end

  @tables ~w(zra_thing zrb_note)

  setup do
    # the task of a test finds the connection through the process that started it
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    before = Application.get_env(:samen_core, RowSecurity)

    on_exit(fn ->
      if before, do: Application.put_env(:samen_core, RowSecurity, before), else: Application.delete_env(:samen_core, RowSecurity)
    end)

    Repo.query!("CREATE TABLE zra_thing (zra_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), zra_org_id uuid NOT NULL, zra_name text NOT NULL)")
    Repo.query!("CREATE TABLE zrb_note (zrb_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), zrb_org_id uuid, zrb_name text)")
    [a, b] = for _ <- 1..2, do: Ecto.UUID.generate()
    Repo.query!("INSERT INTO zra_thing (zra_org_id, zra_name) VALUES ($1::text::uuid, 'a'), ($2::text::uuid, 'b')", [a, b])
    Repo.query!("INSERT INTO zrb_note (zrb_org_id, zrb_name) VALUES ($1::text::uuid, 'a'), ($2::text::uuid, 'b'), (NULL, 'nobody')", [a, b])
    %{a: a, b: b}
  end

  # only the two tables of the test are covered: the other tables of the suite's database are named as left out
  defp switch(on?, tables \\ @tables) do
    others = for table <- Migration.tables(Repo), table.name not in tables, do: table.name
    Application.put_env(:samen_core, RowSecurity, enabled: on?, except: others)
  end

  defp as_bound_user do
    Repo.query!("CREATE ROLE zr_app NOSUPERUSER NOBYPASSRLS")
    Repo.query!("GRANT SELECT, INSERT, UPDATE ON zra_thing, zrb_note TO zr_app")
    Repo.query!("SET LOCAL ROLE zr_app")
  end

  defp locked do
    switch(true)
    Migration.up(Repo)
    as_bound_user()
  end

  defp things, do: Repo.query!("SELECT zra_name FROM zra_thing ORDER BY 1").rows |> List.flatten()
  defp notes, do: Repo.query!("SELECT zrb_name FROM zrb_note ORDER BY 1").rows |> List.flatten()

  describe "whose rows a statement finds" do
    test "a named organization finds its own rows, an unnamed process none, and work across organizations all", %{a: a, b: b} do
      locked()

      assert things() == []
      assert RowSecurity.with_org(a, &things/0) == ["a"]
      assert RowSecurity.with_org(b, &things/0) == ["b"]
      assert RowSecurity.across("a test", &things/0) == ["a", "b"]
      # each block gave back what was named before it
      assert things() == []
    end

    test "a row that belongs to no organization is not the lock's concern", %{a: a} do
      locked()
      assert notes() == ["nobody"]
      assert RowSecurity.with_org(a, &notes/0) == ["a", "nobody"]
    end

    test "in the table of the organizations a row belongs to the organization it is", %{a: a, b: b} do
      domains = Application.get_env(:samen_core, :host_domains)
      on_exit(fn -> Application.put_env(:samen_core, :host_domains, domains) end)
      Application.put_env(:samen_core, :host_domains, [Domain | domains])

      Repo.query!("CREATE TABLE zrc_org (zrc_id uuid PRIMARY KEY, zrc_org_id uuid)")
      Repo.query!("INSERT INTO zrc_org (zrc_id) VALUES ($1::text::uuid), ($2::text::uuid)", [a, b])
      switch(true, ["zrc_org"])
      Migration.up(Repo)
      as_bound_user()
      Repo.query!("RESET ROLE")
      Repo.query!("GRANT SELECT ON zrc_org TO zr_app")
      Repo.query!("SET LOCAL ROLE zr_app")

      orgs = fn -> Repo.query!("SELECT zrc_id::text FROM zrc_org").rows end
      assert RowSecurity.with_org(a, orgs) == [[a]]
      assert RowSecurity.with_org(b, orgs) == [[b]]
      assert orgs.() == []
    end

    test "work across organizations says why" do
      assert_raise FunctionClauseError, fn -> RowSecurity.put_across("") end
      assert_raise FunctionClauseError, fn -> RowSecurity.across("", fn -> :ran end) end
    end

    test "a statement that names no rows is in the log once when the app asks for the report, and one that names them is not", %{a: a} do
      locked()
      assert capture_log(&things/0) == ""

      settings = Application.get_env(:samen_core, RowSecurity)
      Application.put_env(:samen_core, RowSecurity, Keyword.put(settings, :report, true))
      # the list of the covered tables is kept for the life of the app
      kept = {{Samen.RowSecurity.Report, :tables}, Repo}
      before = :persistent_term.get(kept, nil)
      :persistent_term.erase(kept)
      on_exit(fn -> if before, do: :persistent_term.put(kept, before), else: :persistent_term.erase(kept) end)

      assert capture_log(fn -> RowSecurity.with_org(a, &things/0) end) == ""
      assert capture_log(&notes/0) =~ "zrb_note is read or written without naming whose rows"
    end

    test "naming the rows is in no log of the app's statements", %{a: a} do
      switch(true)
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      log = capture_log(fn -> RowSecurity.with_org(a, fn -> Repo.query!("SELECT 'of the app'", [], log: :debug) end) end)
      assert log =~ "of the app"
      refute log =~ "set_config"
    end

    test "an organization cannot write a row of another, nor move one of its own there", %{a: a, b: b} do
      locked()

      RowSecurity.with_org(a, fn ->
        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 Repo.query("INSERT INTO zra_thing (zra_org_id, zra_name) VALUES ($1::text::uuid, 'x')", [b], mode: :savepoint)

        assert {:error, %Postgrex.Error{postgres: %{code: :insufficient_privilege}}} =
                 Repo.query("UPDATE zra_thing SET zra_org_id = $1::text::uuid", [b], mode: :savepoint)

        assert {:ok, %{num_rows: 1}} = Repo.query("INSERT INTO zra_thing (zra_org_id, zra_name) VALUES ($1::text::uuid, 'x')", [a])
      end)
    end

    test "the name changes inside one transaction, and a query that goes round the repo sees the transaction's", %{a: a, b: b} do
      locked()

      RowSecurity.with_org(a, fn ->
        Repo.transaction(fn ->
          assert Ecto.Adapters.SQL.query!(Repo, "SELECT zra_name FROM zra_thing", []).rows == [["a"]]
          assert RowSecurity.with_org(b, &things/0) == ["b"]
          assert things() == ["a"]
        end)
      end)
    end

    test "a task works on the rows of the process that started it", %{a: a} do
      locked()
      assert RowSecurity.with_org(a, fn -> Task.await(Task.async(&things/0)) end) == ["a"]
    end

    test "the name ends with the transaction: the next user of the connection finds none", %{a: a} do
      switch(true)
      # a pool of one real connection, and not the sandbox of the tests
      config = Application.get_env(:samen_core, Repo)
      on_exit(fn -> Application.put_env(:samen_core, Repo, config) end)
      Application.put_env(:samen_core, Repo, Keyword.delete(config, :pool))
      {:ok, pool} = Repo.start_link(name: nil, pool_size: 1)
      Repo.put_dynamic_repo(pool)

      setting = fn -> Repo.query!("SELECT NULLIF(current_setting('samen.org_id', true), ''), NULLIF(current_setting('samen.across', true), '')").rows end
      assert RowSecurity.with_org(a, setting) == [[a, nil]]
      assert setting.() == [[nil, nil]]
      assert RowSecurity.across("a test", setting) == [[nil, "on"]]
      assert setting.() == [[nil, nil]]

      Repo.put_dynamic_repo(Repo)
      Supervisor.stop(pool)
    end

    test "with the switch off the policies are there, and no organization is named", %{a: a} do
      switch(true)
      Migration.up(Repo)
      switch(false)

      # the owner of the tables is not bound by them
      assert RowSecurity.with_org(a, &things/0) == ["a", "b"]
      as_bound_user()
      assert RowSecurity.with_org(a, &things/0) == []
      setting = fn -> Repo.query!("SELECT NULLIF(current_setting('samen.org_id', true), '')").rows end
      assert RowSecurity.with_org(a, fn -> Repo.transaction(setting) end) == {:ok, [[nil]]}
    end
  end

  describe "whose rows a job works on" do
    setup do
      locked()
      :ok
    end

    defp in_job(args, worker \\ "Some.Worker") do
      job = %{args: args, worker: worker}
      Jobs.handle_event([:oban, :job, :start], %{}, %{job: job}, nil)
      found = things()
      Jobs.handle_event([:oban, :job, :stop], %{}, %{job: job}, nil)
      found
    end

    test "those of the organization in its arguments, and none without one, whatever was named before", %{a: a, b: b} do
      RowSecurity.with_org(a, fn ->
        assert in_job(%{"org_id" => b}) == ["b"]
        assert in_job(%{}) == []
        assert things() == ["a"]
      end)
    end

    test "all for a trigger of a resource, and none for a name that only looks like one" do
      # a resource of a domain the app does not register, and one of a domain it does
      assert in_job(%{}, "SamenCore.Support.ApprovalsFixture.Approval.ExpireScanWorker") == ["a", "b"]
      assert in_job(%{}, "Samen.AI.Agent.Run.AgentTurnDueScheduler") == ["a", "b"]

      assert in_job(%{}, "SamenCore.Support.ApprovalsFixture.Approval.SomethingElse") == []
      assert in_job(%{}, "Samen.RowSecurity.Jobs.Worker") == []
    end

    test "the triggers are looked for once, and a job of which that cannot be told gets none" do
      kept = {Jobs, :triggers}
      before = :persistent_term.get(kept, MapSet.new())
      on_exit(fn -> :persistent_term.put(kept, before) end)

      :persistent_term.put(kept, MapSet.new(["Some.Found.Trigger"]))
      assert in_job(%{}, "Some.Found.Trigger") == ["a", "b"]

      :persistent_term.put(kept, :not_a_set)
      capture_log(fn -> assert in_job(%{}, "Some.Found.Trigger") == [] end)
    end

    test "the process is in a job from its start to its end" do
      refute Jobs.in_a_job?()
      Jobs.handle_event([:oban, :job, :start], %{}, %{job: %{args: %{}, worker: "Some.Worker"}}, nil)
      assert Jobs.in_a_job?()
      Jobs.handle_event([:oban, :job, :exception], %{}, %{}, nil)
      refute Jobs.in_a_job?()
    end
  end

  describe "the start of an app" do
    test "is not asked anything with the switch off" do
      switch(false)
      assert Check.problems(Repo) == []
      assert Check.unbound(Repo) == []
      assert Check.boot_check!(Repo, env_reader: fn -> :prod end) == :ok
    end

    test "is refused while a table has no policy, in every environment" do
      switch(true)
      assert [problem] = Check.problems(Repo)
      assert problem =~ "zra_thing, zrb_note"

      log =
        capture_log(fn ->
          assert_raise Samen.Schema.NotReady, ~r/zra_thing, zrb_note/, fn -> Check.boot_check!(Repo, env_reader: fn -> :dev end) end
        end)

      assert log =~ "Row-level security is on"
      assert Check.describe(Repo) =~ "NOT READY"
    end

    test "is refused while a table has the policy and does not ask it" do
      switch(true)
      Migration.up(Repo)
      Repo.query!("ALTER TABLE zra_thing DISABLE ROW LEVEL SECURITY")
      assert [problem] = Check.problems(Repo)
      assert problem =~ "zra_thing"
      refute problem =~ "zrb_note"
    end

    test "asks for the lock among the checks that run before anything serves" do
      switch(true)

      capture_log(fn ->
        assert_raise Samen.Schema.NotReady, ~r/zra_thing, zrb_note/, fn -> Samen.Schema.Status.start_checks(Repo, env_reader: fn -> :dev end) end
      end)
    end

    test "is refused in production for a user the policies do not bind, and said in the log in development" do
      switch(true)
      Migration.up(Repo)
      assert Check.problems(Repo) == []
      assert Check.unbound(Repo) == @tables

      capture_log(fn ->
        assert_raise Samen.Schema.NotReady, ~r/DATABASE_OWNER_URL/, fn -> Check.boot_check!(Repo, env_reader: fn -> :prod end) end
        assert Check.boot_check!(Repo, env_reader: fn -> :dev end) == :ok
      end)

      as_bound_user()
      assert Check.unbound(Repo) == []
      assert Check.boot_check!(Repo, env_reader: fn -> :prod end) == :ok
      assert Check.describe(Repo) == "ready (2 tables)"
    end

    test "names a repo that does not name rows, and a table in `except:` that is not there" do
      switch(true)
      Migration.up(Repo)
      assert Repo.__row_security__()
      assert [problem] = Check.problems(PlainRepo)
      assert problem =~ "use Samen.RowSecurity.Repo"

      settings = Application.get_env(:samen_core, RowSecurity)
      Application.put_env(:samen_core, RowSecurity, Keyword.update!(settings, :except, &["zrz_gone" | &1]))
      assert [problem] = Check.problems(Repo)
      assert problem =~ "zrz_gone"
    end
  end

  describe "mix samen.verify.row_security" do
    alias Mix.Tasks.Samen.Verify.RowSecurity, as: Verify

    test "passes with the switch off, fails on a table without the policy and names it, and passes when all have one" do
      switch(false)
      assert capture_io(fn -> Verify.run([]) end) =~ "the switch is off"

      switch(true)
      failed = capture_io(:stderr, fn -> assert_raise Mix.Error, ~r/FAILED/, fn -> Verify.run(["--repo", inspect(Repo)]) end end)
      assert failed =~ "zra_thing, zrb_note"

      Migration.up(Repo)
      assert capture_io(fn -> Verify.run(["--repo", inspect(Repo)]) end) =~ "OK (2 tables have the policy, without: "
    end
  end

  test "a resource made in an app that has the switch on gets the policy in the migration that makes its table" do
    lines = fn ->
      [app_dir: ".", scope: "Crm", resource: "Widget", abbrev: "wdg", description: "A widget a team offers.", module: "Widgetco", otp_app: :widgetco]
      |> Samen.Gen.Post.build_resource_spec()
      |> Samen.Gen.Post.resource_bindings()
      |> Map.fetch!("row_security_migration_lines")
    end

    switch(false)
    assert lines.() == ""
    switch(true)
    assert lines.() =~ ~r/flush\(\)\s+Samen\.RowSecurity\.Migration\.up\(repo\(\)\)/
    assert Samen.Gen.PostTemplates.resource_migration() =~ "catalog_sync(@resources)<%= row_security_migration_lines %>"
  end

  describe "the policies" do
    test "go on table by table and off again, and a table named in `except:` stays without" do
      switch(true)
      on = fn -> for %{on: true, name: name} <- Migration.tables(Repo), do: name end

      Migration.up(Repo, only: ["zra_thing"])
      assert on.() == ["zra_thing"]
      Migration.up(Repo)
      assert on.() == @tables
      Migration.down(Repo, only: ["zrb_note"])
      assert on.() == ["zra_thing"]
      Migration.down(Repo)
      assert on.() == []
      assert_raise ArgumentError, ~r/zrz_gone/, fn -> Migration.up(Repo, only: ["zrz_gone"]) end
    end

    test "ask for a missing organization only where the column may be empty" do
      switch(true)
      Migration.up(Repo)
      rule = fn table -> Repo.query!("SELECT qual FROM pg_policies WHERE tablename = $1", [table]).rows |> hd() |> hd() end
      assert rule.("zrb_note") =~ "IS NULL"
      refute rule.("zra_thing") =~ "IS NULL"
    end

    test "the user of the app gets its rights on the tables, and may add to the audit trail but not change it" do
      Repo.query!("CREATE ROLE zr_app NOSUPERUSER NOBYPASSRLS")
      Migration.grant(Repo, "zr_app")
      may = fn table, right -> Repo.query!("SELECT has_table_privilege('zr_app', $1, $2)", [table, right]).rows == [[true]] end

      for right <- ~w(SELECT INSERT UPDATE DELETE), do: assert(may.("zra_thing", right))
      for table <- ~w(aud_event aud_chain), right <- ~w(SELECT INSERT), do: assert(may.(table, right))
      for table <- ~w(aud_event aud_chain), right <- ~w(UPDATE DELETE TRUNCATE), do: refute(may.(table, right))
      # a superuser keeps its rights on what it hands over, and joins nothing
      assert Repo.query!("SELECT count(*) FROM pg_auth_members WHERE roleid = 'zr_app'::regrole AND member = current_user::regrole").rows == [[0]]
      assert_raise ArgumentError, fn -> Migration.grant(Repo, "zr_app; DROP TABLE x") end
    end
  end

  describe "the proof" do
    setup do
      switch(true)
      Migration.up(Repo)
      :ok
    end

    test "finds nothing where the lock holds, and leaves nothing behind" do
      assert Proof.failures(Repo) == []
      assert Repo.query!("SELECT count(*) FROM zra_thing").rows == [[2]]
      assert Repo.query!("SELECT count(*) FROM pg_roles WHERE rolname = 'samen_rows_proof'").rows == [[0]]
    end

    test "finds a table without the policy, one that is open to everybody, and one that is closed to its own organization" do
      Repo.query!("ALTER TABLE zra_thing DISABLE ROW LEVEL SECURITY")
      assert Enum.any?(Proof.failures(Repo), &(&1 == "zra_thing: an organization gets a row of another"))
      Repo.query!("ALTER TABLE zra_thing ENABLE ROW LEVEL SECURITY")

      Repo.query!("ALTER POLICY samen_rows ON zra_thing WITH CHECK (true)")
      assert Proof.failures(Repo) == ["zra_thing: an organization writes a row of another"]

      Repo.query!("ALTER POLICY samen_rows ON zra_thing USING (false) WITH CHECK (false)")
      failures = Proof.failures(Repo)
      assert "zra_thing: the organization that is named does not get exactly its own row" in failures
      assert "zra_thing: an organization cannot write a row of its own" in failures
      assert "zra_thing: work across organizations does not get the rows" in failures
    end

    test "is not green over nothing" do
      settings = Application.get_env(:samen_core, RowSecurity)
      Application.put_env(:samen_core, RowSecurity, Keyword.update!(settings, :except, &(@tables ++ &1)))
      assert Proof.failures(Repo) == ["there is no table with an organization column"]
    end
  end

  describe "the owner of the tables" do
    test "without its address the function runs as it is" do
      assert Owner.run(Repo, fn -> :ran end, fn "DATABASE_OWNER_URL" -> nil end) == :ran
    end

    test "with it the function runs as the owner, the audit trail is closed to the other user, and the settings come back" do
      config = Application.get_env(:samen_core, Repo)
      on_exit(fn -> Application.put_env(:samen_core, Repo, config) end)
      Application.put_env(:samen_core, Repo, url: "ecto://zr_app:x@localhost/none", pool_size: 2)

      # the grant after it needs a database that is there, so the function ends the run
      assert catch_throw(
               Owner.run(
                 Repo,
                 fn -> throw({Application.get_env(:samen_core, Repo), Application.get_env(:samen_core, :aud_event_app_role)}) end,
                 fn _ -> "ecto://owner:y@localhost/none" end
               )
             ) == {[pool_size: 2, url: "ecto://owner:y@localhost/none"], "zr_app"}

      assert Application.get_env(:samen_core, Repo) == [url: "ecto://zr_app:x@localhost/none", pool_size: 2]
      assert Application.get_env(:samen_core, :aud_event_app_role) == nil

      Application.put_env(:samen_core, Repo, pool_size: 2)
      assert_raise ArgumentError, ~r/names no user/, fn -> Owner.run(Repo, fn -> :ran end, fn _ -> "ecto://owner:y@localhost/none" end) end
    end
  end
end
