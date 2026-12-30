defmodule Samen.Schema.StatusTest do
  @moduledoc """
  `Samen.Schema.Status.check/2` (ADR-055): is the database at the version this release needs, and when not, what exactly
  is the fix. Never a bare "failed": every refusal names the component, the version the database has and the version the
  code needs, the command to run and the upgrade-guide step.

    * not installed (no version table, or no row) / behind (a lower version) / ok;
    * an unreadable database is `{:error, {:unreadable, _}}`, never "ok";
    * `boot_check!/2` raises with that message in every environment, with no setting that skips it (the generated app's
      application calls it; the tasks that fix or report the state never start the application);
    * `append_only_limitation/1` says when the role the app runs as is a superuser or owns `aud_chain`, and `checked/3`
      logs it once at boot.
  """
  use ExUnit.Case, async: false

  alias Samen.Schema.Status
  alias Samen.SchemaScratch, as: Scratch

  @v1 20_300_701_000_000
  @newest 20_300_702_000_000
  @need Samen.Schema.current_version()

  defmodule Delegate do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, version: 1, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  defmodule Newest do
    use Ecto.Migration
    def up, do: Samen.Schema.up(__MODULE__, otp_app: :samen_core, repo: Samen.SchemaScratch.Repo)
    def down, do: :ok
  end

  # a component one step ahead of what the database is stamped at
  defmodule TwoSteps do
    use Samen.Schema.Component, id: "samen", steps: [Samen.Schema.V01, Samen.Schema.StatusTest.StepTwo]
  end

  defmodule StepTwo do
    @behaviour Samen.Schema.Step
    def tables, do: []
    def meta, do: %{phase: :expand, reversible: true}
    def up(_), do: :ok
    def down(_), do: :ok
  end

  defmodule BrokenRepo do
    def query!(_sql, _params \\ []), do: raise(DBConnection.ConnectionError, "secret-value-in-the-message")
    def query(_sql, _params \\ []), do: {:error, %DBConnection.ConnectionError{message: "secret-value-in-the-message"}}
  end

  setup_all do
    Scratch.start_all!("status")
    :ok
  end

  setup do
    # the scratch database is of an app that has the second lock off (ADR-066), also in a run of this suite with it on
    if locked = Application.get_env(:samen_core, Samen.RowSecurity) do
      Application.delete_env(:samen_core, Samen.RowSecurity)
      on_exit(fn -> Application.put_env(:samen_core, Samen.RowSecurity, locked) end)
    end

    Scratch.reset!()
  end

  defp repo, do: Scratch.Repo
  defp migrate, do: Scratch.migrate(repo(), [{@newest, Newest}])

  test "a database that never had the delegate is not installed, and the message names the fix" do
    assert {:error, {:not_installed, %{component: "samen", have: 0, need: @need}} = reason} = Status.check(repo())

    message = Status.describe(reason)
    assert message =~ "samen"
    assert message =~ "have 0"
    assert message =~ "need #{@need}"
    assert message =~ "mix samen.schema.status"
    assert message =~ "mix ecto.migrate"
    assert message =~ "docs/upgrade/from-v0.1.0.md"
    assert message =~ "C11"
  end

  test "after the delegate ran the database is ok at the needed version" do
    migrate()
    assert {:ok, %{component: "samen", have: @need, need: @need}} = Status.check(repo())
  end

  test "a database stamped lower than the release needs is behind, with both versions in the message" do
    Scratch.migrate(repo(), [{@v1, Delegate}])
    assert {:error, {:behind, %{have: 1, need: 2}} = reason} = Status.check(repo(), component: TwoSteps)
    assert Status.describe(reason) =~ "have 1"
    assert Status.describe(reason) =~ "need 2"
  end

  test "a database that cannot be read is unreadable, value-free, never ok" do
    assert {:error, {:unreadable, reason}} = Status.check(BrokenRepo)
    refute inspect(reason) =~ "secret-value"
    assert Status.describe({:unreadable, reason}) =~ "could not be read"
  end

  describe "boot_check!/2" do
    test "refuses to boot against a database without the kernel schema, naming component, versions, command and guide step" do
      error = assert_raise Samen.Schema.NotReady, fn -> Status.boot_check!(repo()) end
      assert error.message =~ "samen"
      assert error.message =~ "have 0"
      assert error.message =~ "need #{@need}"
      assert error.message =~ "mix ecto.migrate"
      assert error.message =~ "C11"
    end

    test "passes on a migrated database (positive control)" do
      migrate()
      assert :ok = Status.boot_check!(repo())
    end
  end

  describe "checked/3, the pipe an application's start/2 ends with" do
    test "an app whose database lacks the kernel schema does not boot: the supervisor is stopped and the error names the fix" do
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)

      error = assert_raise Samen.Schema.NotReady, fn -> Status.checked({:ok, supervisor}, repo(), true) end
      assert error.message =~ "have 0"
      refute Process.alive?(supervisor)
    end

    test "POSITIVE CONTROL: on a migrated database it hands the started supervisor back; with no repo running it checks nothing" do
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)

      assert {:ok, ^supervisor} = Status.checked({:ok, supervisor}, repo(), false)
      migrate()
      assert {:ok, ^supervisor} = Status.checked({:ok, supervisor}, repo(), true)
      assert Process.alive?(supervisor)
      assert {:error, :boom} = Status.checked({:error, :boom}, repo(), true)
    end
  end

  describe "the child of the start, before what serves" do
    # a child that says that it started, as the endpoint and the job queues are
    defp serves(test) do
      %{id: :serves, start: {Agent, :start_link, [fn -> send(test, :serves) end]}}
    end

    defp start(repo_started? \\ true) do
      Process.flag(:trap_exit, true)
      [{Status, repo()}, serves(self())] |> Supervisor.start_link(strategy: :one_for_one) |> Status.checked(repo(), repo_started?)
    end

    test "a refused start starts nothing behind the checks, and raises the refusal itself" do
      error = assert_raise Samen.Schema.NotReady, fn -> start() end
      assert error.message =~ "have 0"
      assert error.message =~ "mix ecto.migrate"
      refute_received :serves
    end

    test "POSITIVE CONTROL: on a migrated database the child leaves no process and the rest starts" do
      migrate()
      assert {:ok, supervisor} = start()
      assert_received :serves
      assert [{:serves, _, _, _}] = Supervisor.which_children(supervisor)
    end

    test "the checks run once for a start with the child, and again for the next one without it" do
      migrate()
      assert {:ok, first} = [{Status, repo()}] |> Supervisor.start_link(strategy: :one_for_one)
      repo().query!("DELETE FROM samen_schema_version")
      # the child has answered for this start
      assert {:ok, ^first} = Status.checked({:ok, first}, repo(), true)
      # its answer is used up: a start without the child is checked by the pipe
      Process.flag(:trap_exit, true)
      assert_raise Samen.Schema.NotReady, fn -> Status.checked({:ok, first}, repo(), true) end
      refute Process.alive?(first)
    end

    test "another child that fails is handed on as it is, and the next start is checked again" do
      Process.flag(:trap_exit, true)
      migrate()
      broken = %{id: :broken, start: {__MODULE__, :broken, []}}
      failed = Supervisor.start_link([{Status, repo()}, broken], strategy: :one_for_one)
      assert {:error, {:shutdown, {:failed_to_start_child, :broken, :no_port}}} = failed
      assert Status.checked(failed, repo(), true) == failed

      repo().query!("DELETE FROM samen_schema_version")
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)
      assert_raise Samen.Schema.NotReady, fn -> Status.checked({:ok, supervisor}, repo(), true) end
    end

    test "the options of checked/4 reach the checks of the child" do
      assert %{start: {Status, :start_checks, [Some.Repo, [env_reader: _]]}, restart: :temporary} = Status.child_spec({Some.Repo, env_reader: fn -> :prod end})
      assert %{start: {Status, :start_checks, [Some.Repo, []]}} = Status.child_spec(Some.Repo)
    end
  end

  def broken, do: {:error, :no_port}

  describe "the boot log" do
    test "a superuser app role is warned about once at boot, in the log only" do
      migrate()
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)
      %{rows: [[role]]} = repo().query!("SELECT current_user")

      log = ExUnit.CaptureLog.capture_log([level: :warning], fn -> assert {:ok, ^supervisor} = Status.checked({:ok, supervisor}, repo(), true) end)

      assert log =~ "[warning]"
      assert log =~ "the app role #{role} is a superuser"
      assert 1 == length(Regex.scan(~r/is a superuser/, log))
    end

    test "nothing is logged when the repo is not started" do
      {:ok, supervisor} = Supervisor.start_link([], strategy: :one_for_one)
      log = ExUnit.CaptureLog.capture_log([level: :warning], fn -> Status.checked({:ok, supervisor}, repo(), false) end)
      refute log =~ "superuser"
    end
  end

  describe "append_only_limitation/1" do
    test "a superuser app role is named, as the REVOKE cannot bind it" do
      migrate()
      assert Status.append_only_limitation(repo()) =~ "cannot bind"
      assert Status.append_only_limitation(repo()) =~ "superuser"
    end

    test "a role that is neither superuser nor the owner has no limitation (positive control)" do
      migrate()
      role = "status_app_#{:rand.uniform(1_000_000)}"
      repo().query!("CREATE ROLE #{role} NOLOGIN")
      repo().query!("GRANT SELECT ON aud_chain TO #{role}")
      # without USAGE the role cannot see the schema (current_schema() is NULL), the read fails and a nil would pass for the wrong reason
      repo().query!("GRANT USAGE ON SCHEMA public TO #{role}")

      try do
        assert {:ok, nil} =
                 repo().transaction(fn ->
                   repo().query!("SET LOCAL ROLE #{role}")
                   Status.append_only_limitation(repo())
                 end)
      after
        repo().query!("DROP OWNED BY #{role}")
        repo().query!("DROP ROLE #{role}")
      end
    end

    test "a role that inherits the table's ownership through membership is named as an owner" do
      migrate()
      %{rows: [[owner]]} = repo().query!("SELECT o.rolname FROM pg_class c JOIN pg_roles o ON o.oid = c.relowner WHERE c.relname = 'aud_chain' AND c.relnamespace = current_schema()::regnamespace")
      role = "status_member_#{:rand.uniform(1_000_000)}"
      repo().query!("CREATE ROLE #{role} NOLOGIN")
      repo().query!(~s(GRANT "#{owner}" TO #{role}))

      try do
        assert {:ok, limitation} =
                 repo().transaction(fn ->
                   repo().query!("SET LOCAL ROLE #{role}")
                   Status.append_only_limitation(repo())
                 end)

        assert limitation =~ "the app role #{role} owns aud_chain"
      after
        repo().query!("DROP OWNED BY #{role}")
        repo().query!("DROP ROLE #{role}")
      end
    end
  end
end
