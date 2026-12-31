defmodule Samen.RowSecurity.TestRows do
  @moduledoc """
  Runs a suite with the second lock on (ADR-066). A test helper calls it after the migrations and before the sandbox mode:

      if System.get_env("SAMEN_ROW_SECURITY") == "1", do: Samen.RowSecurity.TestRows.on!(MyApp.Repo)

  The connections of the pool then work as a user that is no superuser. It owns the tables, so that a test can still
  change one, and the policies are forced on it (`FORCE ROW LEVEL SECURITY`), so that they bind it all the same.

  The process of a test writes and reads the rows of every organization, as a test does. What the app does gets nothing
  from that: a page, a job, a task and a server in a process of its own, a job that Oban runs in the test, and also the
  callback of a page or a plug that a test calls itself (`mount/3`, `call/2`, …). Those name their rows, or find none.
  """

  alias Samen.RowSecurity
  alias Samen.RowSecurity.{Jobs, Migration}

  @role "samen_rows_test"
  # a page or a plug begins here, and names its rows or has none
  @begins [on_mount: 4, mount: 3, mount: 1, handle_params: 3, call: 2]
  # these go on with what the page named when it began; a test that calls one on a socket it made itself began nothing
  @goes_on [handle_event: 3, handle_info: 2, handle_async: 3, update: 2]
  @entries @begins ++ @goes_on

  @doc "Put the policies on, and reconnect `repo` as a user they bind."
  @spec on!(module()) :: :ok
  def on!(repo) do
    repo.query!("""
    DO $$ BEGIN CREATE ROLE #{@role} NOLOGIN CREATEDB; EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL; END $$
    """)

    # a parameter a few tests set, to write a row its triggers would refuse
    granted = repo.query!("SELECT has_parameter_privilege($1, 'session_replication_role', 'SET') AND pg_has_role($1, 'pg_read_all_stats', 'USAGE')", [@role])

    # the role is the server's, so suites that run at once would make the same change
    if granted.rows != [[true]] do
      repo.query!("GRANT SET ON PARAMETER session_replication_role TO #{@role}")
      # and what the tests of two connections ask: does the other one wait?
      repo.query!("GRANT pg_read_all_stats TO #{@role}")
    end

    Migration.up(repo)
    hand_over(repo)
    for table <- Migration.tables(repo), do: repo.query!(~s(ALTER TABLE "#{table.name}" FORCE ROW LEVEL SECURITY))
    :ok = repo.stop()

    otp_app = repo.config()[:otp_app]
    config = Application.get_env(otp_app, repo, [])
    Application.put_env(otp_app, repo, Keyword.put(config, :after_connect, {__MODULE__, :bind, [repo.config()[:database]]}))
    Application.put_env(:samen_core, RowSecurity, enabled: true, report: true)
    :persistent_term.put(__MODULE__, true)
    {:ok, _} = repo.start_link()
    :ok
  end

  @doc false
  # A test that makes a scratch database starts from the settings of this repo, and is the superuser there.
  def bind(connection, database) do
    if Postgrex.query!(connection, "SELECT current_database()", []).rows == [[database]], do: Postgrex.query!(connection, "SET ROLE #{@role}", [])
  end

  defp hand_over(repo) do
    repo.query!("""
    DO $$
    DECLARE it record;
    BEGIN
      FOR it IN SELECT c.oid::regclass AS name, c.relkind FROM pg_class c
                WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'S')
                  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype IN ('e', 'a', 'i') AND (c.relkind = 'S' OR d.deptype = 'e'))
      LOOP
        EXECUTE format('ALTER %s %s OWNER TO #{@role}',
          CASE it.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE' ELSE 'TABLE' END, it.name);
      END LOOP;
      FOR it IN SELECT p.oid::regprocedure AS name FROM pg_proc p
                WHERE p.pronamespace = 'public'::regnamespace AND p.prokind = 'f'
                  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
      LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO #{@role}', it.name);
      END LOOP;
      FOR it IN SELECT t.oid::regtype AS name FROM pg_type t
                WHERE t.typnamespace = 'public'::regnamespace AND t.typtype IN ('e', 'd')
                  AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = t.oid AND d.deptype = 'e')
      LOOP
        EXECUTE format('ALTER TYPE %s OWNER TO #{@role}', it.name);
      END LOOP;
      EXECUTE 'ALTER SCHEMA public OWNER TO #{@role}';
      EXECUTE format('ALTER DATABASE %I OWNER TO #{@role}', current_database());
      -- the tests of the append-only trigger write past the REVOKE below it, as the superuser of an ordinary run does
      GRANT ALL ON ALL TABLES IN SCHEMA public TO #{@role};
      -- what the owner had by owning them, for the tests that read the rights of the app's user
      GRANT ALL ON ALL TABLES IN SCHEMA public TO CURRENT_USER;
    END $$
    """)
  end

  @doc false
  @spec rows() :: RowSecurity.rows()
  def rows do
    if a_test?() and not in_the_app?(@begins), do: {:across, "a test"}, else: :none
  end

  @doc false
  # whether the statement is one of a test itself, and not of the app
  def of_a_test?, do: a_test?() and not in_the_app?(@entries)

  defp a_test?, do: :persistent_term.get(__MODULE__, false) and test_process?()

  # ExUnit starts the process of a test with a bare spawn; a page, a job, a task and a server come from `:proc_lib`
  defp test_process?, do: is_nil(Process.get(:"$initial_call"))

  # A job a test runs through Oban, inline or by draining a queue, is the app's. Otherwise the stack tells.
  defp in_the_app?(entries) do
    Jobs.in_a_job?() or Enum.any?(stack(), fn {module, name, arity} -> {name, arity} in entries and ours?(module) and entry?(module, name) end)
  end

  # `call/2` is the one of a plug, not any function of that name
  defp entry?(module, :call), do: function_exported?(module, :init, 1)
  defp entry?(_module, _name), do: true

  # Erlang gives no more than 64 calls as terms. A deeper stack is read from its text, which has them all.
  # Phoenix asks for less when it starts, so the depth is asked for each time.
  defp stack do
    :erlang.system_flag(:backtrace_depth, 64)
    {:current_stacktrace, calls} = Process.info(self(), :current_stacktrace)
    if length(calls) < 60, do: for({module, name, arity, _} when is_integer(arity) <- calls, do: {module, name, arity}), else: whole_stack()
  end

  defp whole_stack do
    {:backtrace, text} = Process.info(self(), :backtrace)

    for [_, module, name, arity] <- Regex.scan(~r{\('?(Elixir\.[\w.]+)'?:'?([\w?!]+)'?/(\d+) \+}, text),
        do: {String.to_existing_atom(module), String.to_existing_atom(name), String.to_integer(arity)}
  end

  defp ours?(module) do
    case :application.get_application(module) do
      {:ok, app} -> app in [:samen_core, :samen_web] or app |> Application.spec(:applications) |> List.wrap() |> Enum.member?(:samen_core)
      :undefined -> false
    end
  end
end
