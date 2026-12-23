defmodule Mix.Tasks.SamenWeb.TestSetup do
  @shortdoc "Create + migrate the scratch samen_web_test DB for the render tests"
  @moduledoc """
  Sets up the throwaway `samen_web_test` database that backs `samen_web`'s standalone render
  tests (ADR-009 §6). Drops (if present), creates, and migrates the DB so the test-support
  scope resources + vault routing are live. Run automatically by the `mix test` alias.

  Idempotent: safe to run repeatedly. Only touches the `:test` repo config.
  """
  use Mix.Task

  @requirements ["app.config"]

  @impl true
  def run(_args) do
    # Force the test environment repo config.
    Mix.Task.run("loadpaths")
    Application.ensure_all_started(:ash_postgres)
    Application.ensure_all_started(:ecto_sql)

    # `Module.concat/1` (not a compile-time literal) so a HOST that pulls samen_web as a
    # dep — and therefore does NOT compile samen_web's `test/support` `Samen.WebTest.Repo`
    # — gets no "undefined module" warning when this task module is compiled. The module
    # still resolves at runtime in samen_web's own `:test` env, where the repo exists.
    repo = Module.concat([Samen.WebTest, Repo])

    # Drop + create the scratch DB (Samen.TestDb: waits for the server, raises naming any attached session, never kills one).
    :ok = Samen.TestDb.reset!(repo.config())

    # this repo stays up for the whole suite: a test with committed rows runs two tasks and its own process at once, each
    # on a connection of its own
    {:ok, _} = repo.start_link(pool_size: 6)

    # Quiet the per-column catalog_sync INSERT logging during the one-time migration.
    prev_level = Logger.level()
    Logger.configure(level: :warning)
    Ecto.Migrator.run(repo, migrations_path(), :up, all: true)
    Logger.configure(level: prev_level)

    # The `aud_event` migration creates only the FIXED launch-month (July 2026) partition; in
    # production the daily `Samen.AuditEvent.PartitionManager` Oban job rolls partitions forward,
    # but that job never runs under the render-test harness. Ensure a partition for EVERY month
    # from the launch month through two months ahead, as a production database has one for every
    # month since launch: with only the current months, a test row stamped a day in the past
    # failed on the 1st of each month (`activity_masking_test`, 2026-11-01). Idempotent.
    Module.concat([Samen.AuditEvent, PartitionManager]).ensure_contiguous_partitions(
      repo,
      Date.utc_today(),
      2
    )

    :ok
  end

  defp migrations_path do
    Path.join([File.cwd!(), "priv", "repo", "migrations"])
  end
end
